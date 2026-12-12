//! Spawns and supervises the `remoti-agent` child process.
//!
//! The agent is the same binary the Electron build embeds; the shell only talks
//! to it over its stdio IPC ([`crate::protocol`]). Video payloads are read and
//! counted so the pipe never stalls, and dropped: decoding lands with the
//! framebuffer unit.

use std::io::{BufReader, Read, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread;

use futures::channel::mpsc::{UnboundedReceiver, UnboundedSender, unbounded};
use serde_json::Value;
use tracing::{debug, warn};

use crate::protocol::{self, Inbound};

/// Messages the agent side of the app sends to the UI.
#[derive(Debug, Clone)]
pub enum AgentMessage {
    Event(protocol::AgentEvent),
    /// stdout closed; the supervisor reports the exit code separately.
    StreamClosed,
    Exited(Option<i32>),
}

pub struct AgentProcess {
    commands: Sender<Vec<u8>>,
    frames: Arc<AtomicU64>,
    latest_frame: Arc<Mutex<Option<protocol::VideoFrame>>>,
}

impl AgentProcess {
    /// Starts `remoti-agent` against `signaling_url` and forwards its events.
    pub fn spawn(signaling_url: &str, events: UnboundedSender<AgentMessage>) -> Result<Self, String> {
        let binary = agent_binary()?;
        let mut child = Command::new(&binary)
            .arg("--signaling")
            .arg(signaling_url)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|e| format!("{} başlatılamadı: {e}", binary.display()))?;

        let stdout = child.stdout.take().ok_or("agent stdout unavailable")?;
        let stdin = child.stdin.take().ok_or("agent stdin unavailable")?;

        let frames = Arc::new(AtomicU64::new(0));
        let latest_frame = Arc::new(Mutex::new(None));
        spawn_reader(BufReader::new(stdout), events.clone(), Arc::clone(&frames), Arc::clone(&latest_frame));
        let commands = spawn_writer(stdin);
        spawn_supervisor(child, events);

        Ok(Self { commands, frames, latest_frame })
    }

    pub fn send(&self, command: Value) {
        let frame = protocol::command_frame(&command);
        if self.commands.send(frame).is_err() {
            warn!("agent stdin closed; command dropped");
        }
    }

    /// Video access units received since launch.
    pub fn frames_received(&self) -> u64 {
        self.frames.load(Ordering::Relaxed)
    }

    /// Header of the most recent access unit; the payload is dropped until the
    /// decoder unit lands.
    pub fn latest_frame(&self) -> Option<protocol::VideoFrame> {
        self.latest_frame.lock().ok().and_then(|slot| slot.clone())
    }
}

fn spawn_reader(
    mut stdout: impl Read + Send + 'static,
    events: UnboundedSender<AgentMessage>,
    frames: Arc<AtomicU64>,
    latest_frame: Arc<Mutex<Option<protocol::VideoFrame>>>,
) {
    thread::spawn(move || {
        let mut len = [0u8; 4];
        let mut body = Vec::new();
        loop {
            if stdout.read_exact(&mut len).is_err() {
                break;
            }
            let len = u32::from_le_bytes(len) as usize;
            if len == 0 || len > remoti_core::ipc::MAX_FRAME {
                warn!(len, "agent frame with impossible length; stopping reader");
                break;
            }
            body.resize(len, 0);
            if stdout.read_exact(&mut body).is_err() {
                break;
            }
            let (kind, payload) = (body[0], &body[1..]);
            match protocol::parse_frame(kind, payload) {
                Ok(Some(Inbound::Event(event))) => {
                    if events.unbounded_send(AgentMessage::Event(event)).is_err() {
                        break;
                    }
                }
                Ok(Some(Inbound::Video(frame))) => {
                    frames.fetch_add(1, Ordering::Relaxed);
                    if let Ok(mut slot) = latest_frame.lock() {
                        *slot = Some(frame);
                    }
                }
                Ok(None) => {}
                Err(error) => debug!(%error, "ignored agent frame"),
            }
        }
        let _ = events.unbounded_send(AgentMessage::StreamClosed);
    });
}

fn spawn_writer(mut stdin: impl Write + Send + 'static) -> Sender<Vec<u8>> {
    let (tx, rx) = mpsc::channel::<Vec<u8>>();
    thread::spawn(move || {
        for frame in rx {
            if stdin.write_all(&frame).and_then(|_| stdin.flush()).is_err() {
                break;
            }
        }
        // Dropping stdin sends EOF, which is how the agent learns the shell is gone.
    });
    tx
}

fn spawn_supervisor(mut child: Child, events: UnboundedSender<AgentMessage>) {
    thread::spawn(move || {
        let code = child.wait().ok().and_then(|status| status.code());
        let _ = events.unbounded_send(AgentMessage::Exited(code));
    });
}

/// `REMOTI_AGENT_PATH`, or a `remoti-agent` built next to this binary.
pub fn agent_binary() -> Result<PathBuf, String> {
    if let Ok(path) = std::env::var("REMOTI_AGENT_PATH") {
        return Ok(PathBuf::from(path));
    }
    let exe = if cfg!(windows) { "remoti-agent.exe" } else { "remoti-agent" };
    if let Some(dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(PathBuf::from)) {
        for candidate in [dir.join(exe), dir.join("..").join("release").join(exe)] {
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
    }
    Err("remoti-agent bulunamadı: `cargo build -p remoti-core --bin remoti-agent` çalıştırın \
         veya REMOTI_AGENT_PATH ile yol verin"
        .into())
}

/// Convenience for the UI: spawn plus the receiving end of the event stream.
pub fn start(signaling_url: &str) -> Result<(AgentProcess, UnboundedReceiver<AgentMessage>), String> {
    let (tx, rx) = unbounded();
    let process = AgentProcess::spawn(signaling_url, tx)?;
    Ok((process, rx))
}
