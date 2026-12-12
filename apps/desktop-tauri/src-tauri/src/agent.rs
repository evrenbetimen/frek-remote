//! Supervision of the `remoti-agent` child process.
//!
//! Mirrors `apps/desktop/electron/agent.ts`: spawn with the same arguments, read
//! the length-prefixed stdio channel, restart on crash (with backoff), stop by
//! closing stdin (the agent's own shutdown contract), and never buffer video or
//! input without bound.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tauri::Manager as _;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{Mutex, mpsc};
use tracing::{debug, warn};

use crate::framing::{Frame, FrameReader, FramingError, encode_json};

const MAX_RESTARTS: usize = 5;
const RESTART_WINDOW: Duration = Duration::from_secs(60);
const KILL_GRACE: Duration = Duration::from_secs(2);
/// Video frames buffered between the agent and the webview pull loop. The agent
/// itself queues four, so matching that keeps a burst without adding latency.
const VIDEO_QUEUE: usize = 4;
const KEYFRAME_REPAIR_INTERVAL: Duration = Duration::from_millis(250);
/// Commands larger than this (or a stuck pipe) are dropped instead of queued.
const MAX_STDIN_BACKLOG: usize = 1024 * 1024;

pub type EventSink = Arc<dyn Fn(Value) + Send + Sync>;

struct Slot {
    child: Option<Child>,
    stdin: Option<ChildStdin>,
    generation: u64,
    stopping: bool,
    reconfiguring: bool,
    restarts: Vec<Instant>,
}

pub struct Supervisor {
    binary: PathBuf,
    args: Mutex<Vec<String>>,
    slot: Mutex<Slot>,
    events: EventSink,
    video: mpsc::Sender<Vec<u8>>,
    last_repair: Mutex<Instant>,
    waiting_for_keyframe: Mutex<bool>,
    pub dropped_frames: AtomicU64,
}

impl Supervisor {
    pub fn new(binary: PathBuf, events: EventSink, video: mpsc::Sender<Vec<u8>>) -> Arc<Self> {
        Arc::new(Self {
            binary,
            args: Mutex::new(Vec::new()),
            slot: Mutex::new(Slot {
                child: None,
                stdin: None,
                generation: 0,
                stopping: false,
                reconfiguring: false,
                restarts: Vec::new(),
            }),
            events,
            video,
            last_repair: Mutex::new(Instant::now() - KEYFRAME_REPAIR_INTERVAL),
            waiting_for_keyframe: Mutex::new(false),
            dropped_frames: AtomicU64::new(0),
        })
    }

    pub fn video_channel() -> (mpsc::Sender<Vec<u8>>, mpsc::Receiver<Vec<u8>>) {
        mpsc::channel(VIDEO_QUEUE)
    }

    pub async fn start(self: Arc<Self>, args: Vec<String>) -> anyhow::Result<()> {
        *self.args.lock().await = args;
        {
            let mut slot = self.slot.lock().await;
            slot.stopping = false;
        }
        self.spawn().await
    }

    /// Stops the current agent and starts it again with new arguments.
    pub async fn restart(self: &Arc<Self>, args: Vec<String>) -> anyhow::Result<()> {
        *self.args.lock().await = args;
        self.stop_inner(true).await?;
        {
            let mut slot = self.slot.lock().await;
            slot.stopping = false;
            slot.reconfiguring = false;
        }
        self.spawn().await
    }

    async fn spawn(self: &Arc<Self>) -> anyhow::Result<()> {
        let args = self.args.lock().await.clone();
        let mut command = Command::new(&self.binary);
        command
            .args(&args)
            .arg("ipc")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(err) => {
                let message = format!("{}: {err}", self.binary.display());
                (self.events)(json!({"type": "error", "code": "agent_spawn", "message": message}));
                (self.events)(json!({"type": "agent.exit", "code": null, "restarting": false}));
                return Err(anyhow::anyhow!("cannot spawn the agent: {err}"));
            }
        };
        let stdout = child.stdout.take().expect("piped stdout");
        let stderr = child.stderr.take().expect("piped stderr");
        let stdin = child.stdin.take();
        debug!(binary = %self.binary.display(), "agent spawned");

        let generation = {
            let mut slot = self.slot.lock().await;
            slot.generation += 1;
            slot.child = Some(child);
            slot.stdin = stdin;
            slot.generation
        };

        let reader = self.clone();
        tokio::spawn(async move { reader.pump_stdout(stdout, generation).await });
        let logger = self.clone();
        tokio::spawn(async move { logger.pump_stderr(stderr).await });

        // Reap the child so a crash is noticed and reported even if stdout EOF
        // arrives late.
        let reaper = self.clone();
        tokio::spawn(async move {
            loop {
                let mut slot = reaper.slot.lock().await;
                if slot.generation != generation {
                    return;
                }
                let Some(child) = slot.child.as_mut() else {
                    return;
                };
                match child.try_wait() {
                    Ok(Some(status)) => {
                        slot.child = None;
                        slot.stdin = None;
                        let code = status.code();
                        let stopping = slot.stopping;
                        let reconfiguring = slot.reconfiguring;
                        let now = Instant::now();
                        slot.restarts.retain(|t| now.duration_since(*t) < RESTART_WINDOW);
                        let restarting = !stopping && !reconfiguring && slot.restarts.len() < MAX_RESTARTS;
                        if restarting {
                            slot.restarts.push(now);
                        }
                        let attempt = slot.restarts.len();
                        drop(slot);
                        (reaper.events)(json!({"type": "agent.exit", "code": code, "restarting": restarting}));
                        if restarting {
                            let delay = 250u64 * 2u64.pow(u32::try_from(attempt).unwrap_or(4));
                            warn!(code, delay_ms = delay, "agent exited; restarting");
                            tokio::time::sleep(Duration::from_millis(delay)).await;
                            if !reaper.slot.lock().await.stopping {
                                // Boxed so the supervisor's own future stays finite.
                                tokio::spawn(reaper.respawn_task());
                            }
                        } else if !stopping && !reconfiguring {
                            warn!(code, "agent exited and will not be restarted");
                        }
                        return;
                    }
                    Ok(None) => {}
                    Err(err) => {
                        warn!(error = %err, "cannot poll the agent");
                        return;
                    }
                }
                drop(slot);
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        });
        Ok(())
    }

    fn respawn_task(self: Arc<Self>) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
        Box::pin(async move {
            if let Err(err) = self.spawn().await {
                warn!(error = %err, "restart failed");
            }
        })
    }

    async fn pump_stdout(self: Arc<Self>, mut stdout: tokio::process::ChildStdout, generation: u64) {
        let mut reader = FrameReader::new();
        let mut buf = vec![0u8; 64 * 1024];
        loop {
            let n = match stdout.read(&mut buf).await {
                Ok(0) => break,
                Ok(n) => n,
                Err(err) => {
                    warn!(error = %err, "agent stdout read failed");
                    break;
                }
            };
            if self.slot.lock().await.generation != generation {
                return;
            }
            match reader.push(&buf[..n]) {
                Ok(frames) => {
                    for frame in frames {
                        match frame {
                            Frame::Json(value) => {
                                tracing::debug!(event = %value, "agent event");
                                (self.events)(value)
                            }
                            Frame::Video(body) => self.offer_video(body).await,
                        }
                    }
                }
                Err(err) => {
                    // A corrupted stream cannot be resynchronised: restart.
                    let message = match err {
                        FramingError::Json(e) => format!("malformed event JSON: {e}"),
                        other => other.to_string(),
                    };
                    (self.events)(json!({"type": "error", "code": "ipc_framing", "message": message}));
                    self.kill_current(generation).await;
                    return;
                }
            }
        }
    }

    async fn pump_stderr(self: Arc<Self>, mut stderr: tokio::process::ChildStderr) {
        let mut buf = vec![0u8; 8 * 1024];
        loop {
            match stderr.read(&mut buf).await {
                Ok(0) | Err(_) => return,
                Ok(n) => {
                    let text = String::from_utf8_lossy(&buf[..n]);
                    for line in text.lines() {
                        eprintln!("[agent] {line}");
                    }
                }
            }
        }
    }

    /// Never blocks the reader: when the webview is behind, the frame is dropped
    /// and a keyframe is requested so the next one is decodable on its own. Deltas
    /// stay dropped until that keyframe arrives, so a slow window does not force a
    /// keyframe request per frame.
    async fn offer_video(&self, body: Vec<u8>) {
        let keyframe = body.get(12).is_some_and(|flags| flags & 1 == 1);
        if *self.waiting_for_keyframe.lock().await {
            if !keyframe {
                self.dropped_frames.fetch_add(1, Ordering::Relaxed);
                return;
            }
            *self.waiting_for_keyframe.lock().await = false;
        }
        match self.video.try_send(body) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Full(_)) => {
                self.dropped_frames.fetch_add(1, Ordering::Relaxed);
                *self.waiting_for_keyframe.lock().await = true;
                self.request_keyframe_repair().await;
            }
            Err(mpsc::error::TrySendError::Closed(_)) => {}
        }
    }

    async fn request_keyframe_repair(&self) {
        let mut last = self.last_repair.lock().await;
        if last.elapsed() < KEYFRAME_REPAIR_INTERVAL {
            return;
        }
        *last = Instant::now();
        drop(last);
        self.send(&json!({"type": "viewer.requestKeyframe"})).await;
    }

    pub async fn send(&self, command: &Value) {
        let bytes = encode_json(command);
        let mut slot = self.slot.lock().await;
        let Some(stdin) = slot.stdin.as_mut() else {
            return;
        };
        if bytes.len() > MAX_STDIN_BACKLOG {
            return;
        }
        let is_input = command.get("type").and_then(Value::as_str) == Some("viewer.input");
        let result = if is_input {
            // The agent is not keeping up: drop input rather than queue it.
            match tokio::time::timeout(Duration::from_millis(150), stdin.write_all(&bytes)).await {
                Ok(result) => result,
                Err(_) => Err(std::io::Error::from(std::io::ErrorKind::WouldBlock)),
            }
        } else {
            stdin.write_all(&bytes).await
        };
        match result {
            Ok(()) => {}
            // The pipe is momentarily full: dropping input beats queueing it.
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                debug!("dropping command: agent stdin is backed up");
            }
            Err(err) => {
                debug!(error = %err, "agent stdin write failed");
            }
        }
    }

    async fn kill_current(&self, generation: u64) {
        let mut slot = self.slot.lock().await;
        if slot.generation == generation {
            if let Some(child) = slot.child.as_mut() {
                let _ = child.start_kill();
            }
        }
    }

    pub async fn stop(self: &Arc<Self>) -> anyhow::Result<()> {
        self.stop_inner(false).await
    }

    async fn stop_inner(&self, reconfiguring: bool) -> anyhow::Result<()> {
        let mut slot = self.slot.lock().await;
        slot.stopping = true;
        slot.reconfiguring = reconfiguring;
        // Closing stdin is the agent's shutdown signal; wait for it to leave.
        slot.stdin.take();
        let Some(mut child) = slot.child.take() else {
            return Ok(());
        };
        drop(slot);
        match tokio::time::timeout(KILL_GRACE, child.wait()).await {
            Ok(Ok(_)) => Ok(()),
            _ => {
                let _ = child.start_kill();
                let _ = child.wait().await;
                Ok(())
            }
        }
    }
}

/// Precedence: explicit env override, bundled resource, release build, debug build.
pub fn resolve_binary(app: &tauri::AppHandle) -> PathBuf {
    let exe = if cfg!(windows) { "remoti-agent.exe" } else { "remoti-agent" };
    if let Ok(from_env) = std::env::var("REMOTI_AGENT_PATH") {
        return PathBuf::from(from_env);
    }
    if let Ok(dir) = app.path().resource_dir() {
        let bundled = dir.join("bin").join(exe);
        if bundled.exists() {
            return bundled;
        }
    }
    let repo = repo_root();
    let release = repo.join("target").join("release").join(exe);
    if release.exists() {
        return release;
    }
    repo.join("target").join("debug").join(exe)
}

/// Walks up from the executable until the workspace root is found.
fn repo_root() -> PathBuf {
    let mut dir = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf));
    while let Some(candidate) = dir {
        if candidate.join("Cargo.toml").exists() && candidate.join("crates").exists() {
            return candidate;
        }
        dir = candidate.parent().map(Path::to_path_buf);
    }
    PathBuf::from(".")
}
