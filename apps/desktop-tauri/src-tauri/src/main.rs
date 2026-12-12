//! `frek-shell`: the Tauri 2 desktop shell for Frek Remote.
//!
//! The window hosts the existing React renderer (apps/desktop) unchanged; this
//! process owns the `remoti-agent` child, the length-prefixed stdio channel and
//! the settings file, which is what the Electron main process does today.
//!
//! * Commands: `shell_ready`, `send_command`, `pull_video`, `get_settings`,
//!   `set_signaling`, `open_privacy`.
//! * Events: agent `UiEvent`s re-emitted on the `remoti:event` channel, plus a
//!   synthetic `agent.exit` when the child process goes away.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod agent;
mod framing;
mod settings;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};
use tauri::{Emitter, Manager, RunEvent, WebviewUrl, WebviewWindowBuilder};

use agent::Supervisor;

/// Used when the user has not saved a server address in the app.
fn default_signaling_url() -> String {
    std::env::var("REMOTI_SIGNALING_URL").unwrap_or_else(|_| "wss://signal.frek.org/ws".to_string())
}
/// Events that are not state, so they are not replayed to a reloading page.
const TRANSIENT: [&str; 2] = ["error", "stats"];
/// Commands the window may forward to the agent.
const COMMAND_TYPES: [&str; 11] = [
    "host.start",
    "host.stop",
    "host.rotatePassword",
    "host.setControl",
    "viewer.connect",
    "viewer.disconnect",
    "viewer.input",
    "viewer.requestKeyframe",
    "viewer.report",
    "permissions.check",
    "permissions.request",
];

struct Signaling {
    url: String,
    custom: bool,
}

struct Shell {
    supervisor: Arc<Supervisor>,
    /// Latest state-bearing event per key, replayed when the window (re)loads.
    replay: Mutex<Vec<(String, Value)>>,
    video: tokio::sync::Mutex<tokio::sync::mpsc::Receiver<Vec<u8>>>,
    signaling: Mutex<Signaling>,
}

impl Shell {
    fn remember(&self, event: &Value) {
        if event["type"] == "agent.exit" {
            self.replay.lock().expect("replay lock").clear();
        }
        if event["type"] == "host.stopped" {
            self.replay.lock().expect("replay lock").retain(|(key, _)| key != "host.ready");
        }
        if event["type"].as_str().is_some_and(|t| TRANSIENT.contains(&t)) {
            return;
        }
        let base = event["type"].as_str().unwrap_or_default().to_string();
        let key = match event.get("role").and_then(Value::as_str) {
            Some(role) => format!("{base}:{role}"),
            None => base,
        };
        let mut replay = self.replay.lock().expect("replay lock");
        match replay.iter_mut().find(|(k, _)| *k == key) {
            Some(entry) => entry.1 = event.clone(),
            None => replay.push((key, event.clone())),
        }
    }
}

fn agent_args(signaling_url: &str) -> Vec<String> {
    vec!["--signaling".to_string(), signaling_url.to_string(), "--log-format".to_string(), "json".to_string()]
}

fn platform_name() -> &'static str {
    if cfg!(target_os = "macos") {
        "darwin"
    } else if cfg!(windows) {
        "win32"
    } else {
        "linux"
    }
}

fn settings_path(app: &tauri::AppHandle) -> std::path::PathBuf {
    app.path().app_config_dir().unwrap_or_else(|_| std::path::PathBuf::from(".")).join("settings.json")
}

fn signaling_settings(shell: &Shell) -> Value {
    let signaling = shell.signaling.lock().expect("signaling lock");
    json!({ "url": signaling.url, "custom": signaling.custom, "defaultUrl": default_signaling_url() })
}

#[tauri::command]
async fn shell_ready(state: tauri::State<'_, Shell>) -> Result<Value, String> {
    state.supervisor.send(&json!({ "type": "permissions.check" })).await;
    let events: Vec<Value> = state.replay.lock().expect("replay lock").iter().map(|(_, v)| v.clone()).collect();
    Ok(json!({
        "platform": platform_name(),
        "signaling": signaling_settings(&state),
        "events": events,
    }))
}

#[tauri::command]
async fn send_command(state: tauri::State<'_, Shell>, cmd: Value) -> Result<(), String> {
    let kind = cmd.get("type").and_then(Value::as_str).unwrap_or_default();
    if !COMMAND_TYPES.contains(&kind) {
        return Err(format!("unknown command {kind}"));
    }
    state.supervisor.send(&cmd).await;
    Ok(())
}

/// Long-poll for the next video access unit. The body is the agent's 16-byte
/// video header plus the Annex B payload; an empty body means "nothing yet".
#[tauri::command]
async fn pull_video(state: tauri::State<'_, Shell>) -> Result<tauri::ipc::Response, String> {
    let mut video = state.video.lock().await;
    let body = match tokio::time::timeout(Duration::from_millis(1000), video.recv()).await {
        Ok(Some(body)) => body,
        _ => Vec::new(),
    };
    Ok(tauri::ipc::Response::new(body))
}

#[tauri::command]
async fn get_settings(state: tauri::State<'_, Shell>) -> Result<Value, String> {
    Ok(signaling_settings(&state))
}

#[tauri::command]
async fn set_signaling(
    app: tauri::AppHandle,
    state: tauri::State<'_, Shell>,
    url: Option<String>,
) -> Result<Value, String> {
    let next = match &url {
        None => default_signaling_url(),
        Some(input) => match settings::normalize_signaling_url(input) {
            Ok(url) => url,
            Err(error) => return Ok(json!({ "ok": false, "error": error })),
        },
    };
    let saved = settings::Settings { signaling_url: if url.is_some() { Some(next.clone()) } else { None } };
    if let Err(err) = settings::save(&settings_path(&app), &saved) {
        return Ok(json!({ "ok": false, "error": format!("Ayar kaydedilemedi: {err}") }));
    }
    let previous = {
        let mut signaling = state.signaling.lock().expect("signaling lock");
        let previous = signaling.url.clone();
        signaling.url = next.clone();
        signaling.custom = url.is_some();
        previous
    };
    if previous != next {
        if let Err(err) = state.supervisor.restart(agent_args(&next)).await {
            return Ok(json!({ "ok": false, "error": format!("Agent yeniden başlatılamadı: {err}") }));
        }
    }
    Ok(json!({ "ok": true, "url": next }))
}

/// Sends the user to the matching macOS privacy pane. The agent's own prompts
/// (and `permissions.request`) are what actually grant access.
#[tauri::command]
async fn open_privacy(kind: String) -> Result<(), String> {
    if !cfg!(target_os = "macos") {
        return Ok(());
    }
    let pane = if kind == "accessibility" { "Privacy_Accessibility" } else { "Privacy_ScreenCapture" };
    std::process::Command::new("open")
        .arg(format!("x-apple.systempreferences:com.apple.preference.security?{pane}"))
        .status()
        .map_err(|e| e.to_string())?;
    Ok(())
}

/// Dev-only: a scripted viewer session (`window.__FREK_SELFTEST`) reports what
/// the canvas actually contains, so the video path can be verified on a machine
/// where screen capture is unavailable. Writes `report.json` and `canvas.png`
/// into `$FREK_SELFTEST_OUT`.
/// Dev-only breadcrumb from the webview, printed to the shell's stderr.
#[cfg(debug_assertions)]
#[tauri::command]
async fn shell_trace(payload: Value) -> Result<(), String> {
    eprintln!("[trace] {payload}");
    Ok(())
}

#[cfg(debug_assertions)]
#[tauri::command]
async fn selftest_report(mut payload: Value, png: Option<String>) -> Result<(), String> {
    use base64::Engine as _;
    let dir = std::env::var("FREK_SELFTEST_OUT").unwrap_or_else(|_| "/tmp/frek-selftest".to_string());
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    if let Some(data_url) = png.as_deref() {
        let encoded = data_url.split_once(',').map(|(_, d)| d).unwrap_or(data_url);
        if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(encoded) {
            std::fs::write(std::path::Path::new(&dir).join("canvas.png"), bytes).map_err(|e| e.to_string())?;
            if let Some(map) = payload.as_object_mut() {
                map.insert("png".into(), json!("canvas.png"));
            }
        }
    }
    let text = serde_json::to_string_pretty(&payload).map_err(|e| e.to_string())?;
    std::fs::write(std::path::Path::new(&dir).join("report.json"), &text).map_err(|e| e.to_string())?;
    eprintln!("[selftest]\n{text}");
    std::process::exit(0);
}

/// macOS shows the bundle icon in the Dock; a development run has no bundle, so
/// set it from the icon we ship. `apps/desktop/electron/main.ts` does the same
/// with `app.dock.setIcon`.
#[cfg(target_os = "macos")]
fn apply_dock_icon() {
    use objc2::AnyThread as _;
    use objc2_app_kit::{NSApplication, NSImage};
    use objc2_foundation::{MainThreadMarker, NSData};

    let Some(marker) = MainThreadMarker::new() else {
        return;
    };
    let bytes = include_bytes!("../icons/128x128@2x.png");
    let data = NSData::with_bytes(bytes);
    let Some(image) = NSImage::initWithData(NSImage::alloc(), &data) else {
        return;
    };
    // SAFETY: called once on the main thread during setup, and the image outlives
    // the call that retains it.
    unsafe { NSApplication::sharedApplication(marker).setApplicationIconImage(Some(&image)) };
}

fn main() {
    // Panics inside supervisor tasks are otherwise swallowed by the runtime.
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        eprintln!("[panic] {info}");
        default_hook(info);
    }));
    let filter = tracing_subscriber::EnvFilter::try_from_env("FREK_LOG")
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt().with_env_filter(filter).try_init();

    let app = tauri::Builder::default()
        .setup(|app| {
            #[cfg(target_os = "macos")]
            apply_dock_icon();
            let handle = app.handle().clone();

            // Settings: our own file, or the Electron install's on first run.
            let file = settings_path(&handle);
            let loaded = if file.exists() {
                settings::load(&file)
            } else {
                settings::legacy_settings_file().map(|legacy| settings::load(&legacy)).unwrap_or_default()
            };
            let signaling = Signaling {
                url: loaded.signaling_url.clone().unwrap_or_else(default_signaling_url),
                custom: loaded.signaling_url.is_some(),
            };
            let initial_url = signaling.url.clone();

            let (video_tx, video_rx) = Supervisor::video_channel();
            let events: agent::EventSink = {
                let handle = handle.clone();
                Arc::new(move |event: Value| {
                    if let Some(shell) = handle.try_state::<Shell>() {
                        shell.remember(&event);
                    }
                    let _ = handle.emit("remoti:event", event);
                })
            };
            let supervisor = Supervisor::new(agent::resolve_binary(&handle), events, video_tx);

            app.manage(Shell {
                supervisor: supervisor.clone(),
                replay: Mutex::new(Vec::new()),
                video: tokio::sync::Mutex::new(video_rx),
                signaling: Mutex::new(signaling),
            });

            #[cfg(debug_assertions)]
            let selftest = std::env::var("FREK_SELFTEST_ID")
                .ok()
                .zip(std::env::var("FREK_SELFTEST_PASSWORD").ok())
                .map(|(device_id, password)| {
                    format!("window.__FREK_SELFTEST = {{ deviceId: {device_id:?}, password: {password:?} }};")
                });
            #[cfg(not(debug_assertions))]
            let selftest: Option<String> = None;

            let selftest_active = selftest.is_some();
            let mut window = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                .title("Frek Remote")
                .inner_size(1280.0, 800.0)
                .min_inner_size(900.0, 600.0)
                // A remote desktop must keep decoding and painting when another
                // window is in front; WKWebView throttles timers and rAF otherwise.
                .background_throttling(tauri::utils::config::BackgroundThrottlingPolicy::Disabled)
                .initialization_script(include_str!("shim.js"));
            if let Some(script) = &selftest {
                window = window.initialization_script(script.clone());
            }
            window
                .on_page_load(|webview, payload| {
                    tracing::debug!(event = ?payload.event(), url = %payload.url(), "webview page load");
                    let _ = webview;
                })
                .on_navigation(|url| {
                    // Keep the window on our own document; nothing else loads here.
                    matches!(url.scheme(), "tauri" | "asset")
                        || (url.scheme() == "http" && url.host_str() == Some("localhost"))
                })
                .build()?;

            #[cfg(debug_assertions)]
            if selftest_active {
                // Measure with the window in front: an occluded WKWebView runs its
                // timers and rAF slower, which is not what a person sees.
                if let Some(window) = app.get_webview_window("main") {
                    let _ = window.set_focus();
                }
            }

            let starter = supervisor.clone();
            tauri::async_runtime::spawn(async move {
                if let Err(err) = starter.start(agent_args(&initial_url)).await {
                    tracing::error!(error = %err, "cannot start the agent");
                }
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            shell_ready,
            send_command,
            pull_video,
            get_settings,
            set_signaling,
            open_privacy,
            #[cfg(debug_assertions)]
            shell_trace,
            #[cfg(debug_assertions)]
            selftest_report
        ])
        .build(tauri::generate_context!())
        .expect("failed to build the Frek Remote shell");

    app.run(|handle, event| {
        if let RunEvent::Exit = event {
            if let Some(shell) = handle.try_state::<Shell>() {
                let supervisor = shell.supervisor.clone();
                tauri::async_runtime::block_on(async move {
                    let _ = supervisor.stop().await;
                });
            }
        }
    });
}
