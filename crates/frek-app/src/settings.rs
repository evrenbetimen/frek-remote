//! Persistent settings.
//!
//! `settings.json` is shared with the Electron build (same app-support folder,
//! same `signalingUrl` key) so switching shells keeps the chosen server. The
//! recent-host list lives in its own file because the Electron build rewrites
//! `settings.json` wholesale and would drop keys it does not know.

use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use url::Url;

use crate::state::RecentHost;

pub const DEFAULT_SIGNALING_URL: &str = "wss://signal.remoti.app/ws";
const LOOPBACK: [&str; 3] = ["localhost", "127.0.0.1", "[::1]"];

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Settings {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signaling_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredHost {
    device_id: String,
}

pub fn default_signaling_url() -> String {
    std::env::var("REMOTI_SIGNALING_URL").unwrap_or_else(|_| DEFAULT_SIGNALING_URL.to_owned())
}

/// Per-user application data folder, matching Electron's `userData` on each OS.
pub fn data_dir() -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from);
    if cfg!(target_os = "macos") {
        return home.unwrap_or_default().join("Library").join("Application Support").join("Frek Remote");
    }
    if cfg!(target_os = "windows") {
        return std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_default().join("Frek Remote");
    }
    if let Some(dir) = std::env::var_os("XDG_CONFIG_HOME") {
        return PathBuf::from(dir).join("remoti");
    }
    home.unwrap_or_default().join(".config").join("remoti")
}

pub fn settings_path() -> PathBuf {
    data_dir().join("settings.json")
}

pub fn recent_hosts_path() -> PathBuf {
    data_dir().join("recent-hosts.json")
}

pub fn load_settings(path: &Path) -> Settings {
    let Ok(text) = fs::read_to_string(path) else {
        return Settings::default();
    };
    let Ok(mut settings) = serde_json::from_str::<Settings>(&text) else {
        return Settings::default();
    };
    // A stored address that no longer validates falls back to the default.
    settings.signaling_url = settings
        .signaling_url
        .and_then(|url| normalize_signaling_url(&url).ok())
        .filter(|url| *url != DEFAULT_SIGNALING_URL);
    settings
}

pub fn save_settings(path: &Path, settings: &Settings) -> std::io::Result<()> {
    write_json(path, settings)
}

pub fn load_recent_hosts(path: &Path) -> Vec<RecentHost> {
    let Ok(text) = fs::read_to_string(path) else {
        return Vec::new();
    };
    serde_json::from_str::<Vec<StoredHost>>(&text)
        .map(|hosts| hosts.into_iter().map(|h| RecentHost { device_id: h.device_id, last_state: None }).collect())
        .unwrap_or_default()
}

pub fn save_recent_hosts(path: &Path, hosts: &[RecentHost]) -> std::io::Result<()> {
    let stored: Vec<StoredHost> = hosts.iter().map(|h| StoredHost { device_id: h.device_id.clone() }).collect();
    write_json(path, &stored)
}

pub fn save_recent_hosts_default(hosts: &[RecentHost]) {
    if let Err(error) = save_recent_hosts(&recent_hosts_path(), hosts) {
        tracing::warn!(%error, "could not persist recent hosts");
    }
}

fn write_json<T: Serialize>(path: &Path, value: &T) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let body = serde_json::to_vec_pretty(value).map_err(std::io::Error::other)?;
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, body)?;
    fs::rename(&tmp, path)
}

/// Turns user input into a signaling URL. Accepts bare hosts and http(s) URLs
/// (mapped to ws(s)), defaults the path to `/ws`, and only allows plain `ws://`
/// for loopback development servers. Mirrors `apps/desktop/electron/settings.ts`.
pub fn normalize_signaling_url(input: &str) -> Result<String, String> {
    let raw = input.trim();
    if raw.is_empty() {
        return Err("Sunucu adresi boş olamaz.".into());
    }
    let has_scheme = raw.contains("://");
    let candidate = if has_scheme { raw.to_owned() } else { format!("wss://{raw}") };
    let mut url = Url::parse(&candidate)
        .map_err(|_| "Geçerli bir adres girin, örneğin wss://remoti.example.com/ws".to_owned())?;
    let scheme = match url.scheme() {
        "https" | "wss" => "wss",
        "http" | "ws" => "ws",
        _ => return Err("Adres wss:// ile başlamalı.".into()),
    };
    if scheme == "ws" && !LOOPBACK.contains(&url.host_str().unwrap_or_default()) {
        return Err("Şifresiz ws:// yalnızca bu bilgisayardaki bir sunucu için kullanılabilir; wss:// kullanın.".into());
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err("Adres kullanıcı adı veya parola içeremez.".into());
    }
    if url.host_str().is_none() {
        return Err("Adres bir sunucu adı içermeli.".into());
    }
    url.set_scheme(scheme).map_err(|_| "Adres wss:// ile başlamalı.".to_owned())?;
    if url.path().is_empty() || url.path() == "/" {
        url.set_path("/ws");
    }
    url.set_fragment(None);
    Ok(url.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_like_the_electron_build() {
        assert_eq!(normalize_signaling_url("remoti.example.com").unwrap(), "wss://remoti.example.com/ws");
        assert_eq!(normalize_signaling_url("https://example.com/sig").unwrap(), "wss://example.com/sig");
        assert_eq!(normalize_signaling_url("ws://localhost:8080").unwrap(), "ws://localhost:8080/ws");
        assert!(normalize_signaling_url("ws://example.com").is_err());
        assert!(normalize_signaling_url("ftp://example.com").is_err());
        assert!(normalize_signaling_url("   ").is_err());
        assert!(normalize_signaling_url("wss://user:pw@example.com").is_err());
    }

    #[test]
    fn settings_round_trip_through_disk() {
        let dir = std::env::temp_dir().join(format!("frek-app-test-{}", std::process::id()));
        let path = dir.join("settings.json");
        save_settings(&path, &Settings { signaling_url: Some("wss://example.com/ws".into()) }).unwrap();
        assert_eq!(load_settings(&path).signaling_url.as_deref(), Some("wss://example.com/ws"));

        let hosts_path = dir.join("recent.json");
        save_recent_hosts(&hosts_path, &[RecentHost { device_id: "123456789".into(), last_state: None }]).unwrap();
        let hosts = load_recent_hosts(&hosts_path);
        assert_eq!(hosts.len(), 1);
        assert_eq!(hosts[0].device_id, "123456789");
        let _ = fs::remove_dir_all(dir);
    }
}
