//! Signals the shell uses: the saved server address and its normalization rules.
//! Ported from `apps/desktop/electron/settings.ts` so both shells accept the same
//! input and share the same file format.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct Settings {
    /// Signaling WebSocket URL chosen by the user; absent means the built-in default.
    #[serde(rename = "signalingUrl", skip_serializing_if = "Option::is_none")]
    pub signaling_url: Option<String>,
}

/// Turns user input into a signaling URL, or returns a Turkish error message.
/// Accepts bare hosts and http(s) URLs (mapped to ws(s)), defaults the path to
/// `/ws`, and only allows unencrypted `ws://` for loopback development servers.
pub fn normalize_signaling_url(input: &str) -> Result<String, String> {
    let raw = input.trim();
    if raw.is_empty() {
        return Err("Sunucu adresi boş olamaz.".into());
    }
    let has_scheme = raw
        .find("://")
        .map(|idx| {
            let prefix = &raw[..idx];
            let mut chars = prefix.chars();
            chars.next().is_some_and(|c| c.is_ascii_alphabetic())
                && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
        })
        .unwrap_or(false);
    let candidate = if has_scheme { raw.to_string() } else { format!("wss://{raw}") };
    let mut url = tauri::Url::parse(&candidate)
        .map_err(|_| "Geçerli bir adres girin, örneğin wss://signal.frek.org/ws".to_string())?;
    match url.scheme() {
        "https" => {
            let _ = url.set_scheme("wss");
        }
        "http" => {
            let _ = url.set_scheme("ws");
        }
        "ws" | "wss" => {}
        _ => return Err("Adres wss:// ile başlamalı.".into()),
    }
    if url.scheme() == "ws" && !matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]")) {
        return Err(
            "Şifresiz ws:// yalnızca bu bilgisayardaki bir sunucu için kullanılabilir; wss:// kullanın."
                .into(),
        );
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err("Adres kullanıcı adı veya parola içeremez.".into());
    }
    if url.path().is_empty() || url.path() == "/" {
        url.set_path("/ws");
    }
    url.set_fragment(None);
    Ok(url.to_string())
}

#[cfg(test)]
pub fn settings_file(dir: &Path) -> PathBuf {
    dir.join("settings.json")
}

/// The Electron build's folder (`~/Library/Application Support/Remoti`), read
/// once when the shell has no settings of its own so a dogfooding install keeps
/// the server address it was already using.
pub fn legacy_settings_file() -> Option<PathBuf> {
    let base = std::env::var_os("HOME").map(PathBuf::from)?;
    let file = base.join("Library").join("Application Support").join("Remoti").join("settings.json");
    file.exists().then_some(file)
}

pub fn load(file: &Path) -> Settings {
    let Ok(text) = std::fs::read_to_string(file) else {
        return Settings::default();
    };
    let Ok(Settings { signaling_url }) = serde_json::from_str::<Settings>(&text) else {
        return Settings::default();
    };
    match signaling_url.map(|url| normalize_signaling_url(&url)) {
        Some(Ok(url)) => Settings { signaling_url: Some(url) },
        _ => Settings::default(),
    }
}

/// Writes atomically so a crash mid-write never leaves a truncated file.
pub fn save(file: &Path, settings: &Settings) -> std::io::Result<()> {
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = file.with_extension(format!("json.{}.tmp", std::process::id()));
    std::fs::write(&tmp, format!("{}\n", serde_json::to_string_pretty(settings)?))?;
    std::fs::rename(&tmp, file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_hosts_and_http_urls() {
        assert_eq!(normalize_signaling_url("signal.frek.org").unwrap(), "wss://signal.frek.org/ws");
        assert_eq!(normalize_signaling_url("https://signal.frek.org").unwrap(), "wss://signal.frek.org/ws");
        assert_eq!(normalize_signaling_url("  wss://a.example/custom  ").unwrap(), "wss://a.example/custom");
        assert_eq!(normalize_signaling_url("http://127.0.0.1:8080").unwrap(), "ws://127.0.0.1:8080/ws");
        assert_eq!(normalize_signaling_url("ws://localhost:9000/ws").unwrap(), "ws://localhost:9000/ws");
    }

    #[test]
    fn rejects_unsafe_or_malformed_input() {
        assert!(normalize_signaling_url("   ").is_err());
        assert!(normalize_signaling_url("ws://example.com/ws").is_err());
        assert!(normalize_signaling_url("ftp://example.com").is_err());
        assert!(normalize_signaling_url("wss://user:pass@example.com").is_err());
        assert!(normalize_signaling_url("wss://").is_err());
    }

    #[test]
    fn round_trips_through_the_settings_file() {
        let dir = std::env::temp_dir().join(format!("frek-settings-{}", std::process::id()));
        let file = settings_file(&dir);
        save(&file, &Settings { signaling_url: Some("wss://signal.example/ws".into()) }).unwrap();
        assert_eq!(load(&file).signaling_url.as_deref(), Some("wss://signal.example/ws"));
        std::fs::write(&file, "{ not json").unwrap();
        assert!(load(&file).signaling_url.is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
