//! `frek-app`: the native Frek Remote shell.
//!
//! Runs on GPUI (Zed's GPU-accelerated Rust UI) and drives the existing
//! `remoti-agent` binary over its stdio IPC, the same contract the Electron
//! build uses. `cargo run -p frek-app` starts it; the agent must be built
//! (`cargo build -p remoti-core --bin remoti-agent`) or pointed at with
//! `REMOTI_AGENT_PATH`.

mod agent;
mod app;
mod protocol;
mod settings;
mod state;
mod theme;
mod ui;

use gpui::{App, AppContext as _, Bounds, TitlebarOptions, WindowBounds, WindowOptions, px, size};
use gpui_platform::application;

fn main() {
    init_logging();

    application().run(|cx: &mut App| {
        cx.on_window_closed(|cx, _| {
            if cx.windows().is_empty() {
                cx.quit();
            }
        })
        .detach();

        let bounds = Bounds::centered(None, size(px(1280.), px(820.)), cx);
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            window_min_size: Some(size(px(980.), px(620.))),
            titlebar: Some(TitlebarOptions {
                title: Some("Frek Remote".into()),
                appears_transparent: false,
                traffic_light_position: None,
            }),
            ..Default::default()
        };
        let window = cx
            .open_window(options, |window, cx| cx.new(|cx| app::FrekApp::new(window, cx)))
            .expect("could not open the Frek Remote window");
        cx.activate(true);

        #[cfg(feature = "screenshot")]
        if let Some(path) = screenshot_path() {
            capture_then_quit(window, path, cx);
        }
        #[cfg(not(feature = "screenshot"))]
        let _ = window;
    });
}

/// `frek-app --screenshot <file.png>`: renders the live window to a PNG and
/// exits. Used for docs and for reviewing the shell on machines where the
/// terminal has no screen-recording permission. Needs the `screenshot` feature.
#[cfg(feature = "screenshot")]
fn screenshot_path() -> Option<std::path::PathBuf> {
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        if arg == "--screenshot" {
            return args.next().map(std::path::PathBuf::from);
        }
    }
    None
}

#[cfg(feature = "screenshot")]
fn capture_then_quit(window: gpui::WindowHandle<app::FrekApp>, path: std::path::PathBuf, cx: &mut App) {
    cx.spawn(async move |cx: &mut gpui::AsyncApp| {
        // Let a few frames land so the agent's first events are on screen.
        cx.background_executor().timer(std::time::Duration::from_millis(2000)).await;
        let image = window.update(cx, |_, window, _| window.render_to_image());
        match image {
            Ok(Ok(image)) => match image.save(&path) {
                Ok(()) => eprintln!("wrote {}", path.display()),
                Err(error) => eprintln!("could not write {}: {error}", path.display()),
            },
            Ok(Err(error)) => eprintln!("could not render the window: {error}"),
            Err(error) => eprintln!("could not reach the window: {error}"),
        }
        cx.update(|cx| cx.quit());
    })
    .detach();
}

fn init_logging() {
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("warn,frek_app=info"));
    let _ = tracing_subscriber::fmt().with_env_filter(filter).with_target(false).try_init();
}
