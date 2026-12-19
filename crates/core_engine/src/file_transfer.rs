//! File transfer over its own QUIC stream.
//!
//! One bidirectional stream carries one file, opened by the sender:
//! `tag 0xB0 || open marker || header record || chunk records || terminator`.
//! It never shares the control stream, so a multi-gigabyte file cannot delay
//! input or clipboard, and QUIC's own flow control paces the sender without an
//! application-level window.
//!
//! The reverse half of the same stream carries the receiver's verdict once:
//! `0` for a stored file, `1` for a refusal, then a length-prefixed reason. That
//! makes a refusal or a truncation something the sender can show the user
//! instead of a progress bar that quietly stops.
//!
//! Cancel is the one thing that cannot ride the data stream — the sender is
//! blocked inside a write — so either side may send
//! [`remoti_proto::wire::WireMessage::FileCancel`] on the control channel.

use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use quinn::{RecvStream, SendStream};
use remoti_proto::decode_binary;
use remoti_proto::encode_binary;
use remoti_proto::wire::{FileHeader, WireMessage};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Mutex as AsyncMutex, mpsc};
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::ipc::{FileDirection, FileState, SessionRole, UiEvent, UiSink};
use crate::transport::{FileStreams, SecureSender};

/// 64 KiB per record: far inside the record cap, one `write_all` per chunk so
/// QUIC flow control does the pacing.
pub const CHUNK: usize = 64 * 1024;
/// Hard ceiling per file. Above this the receiver refuses instead of filling a
/// disk it may need for something else.
pub const MAX_FILE_BYTES: u64 = 512 * 1024 * 1024;
/// Never accept a file that would leave the host with less than this free.
pub const MIN_FREE_BYTES: u64 = 512 * 1024 * 1024;
/// Progress is reported at most this often, so a fast transfer cannot flood the
/// UI channel with events.
const PROGRESS_STEP: u64 = 256 * 1024;
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
const MAX_NAME_LEN: usize = 120;
/// Header, verdict and reason records are tiny; anything larger is a peer
/// mistake and is refused rather than buffered.
const MAX_HEADER_RECORD: usize = 4 * 1024;
const VERDICT_OK: u8 = 0;
const VERDICT_REJECTED: u8 = 1;
const VERDICT_FAILED: u8 = 2;
const OPEN_WAIT: Duration = Duration::from_secs(5);
const VERDICT_WAIT: Duration = Duration::from_secs(5);

/// Commands the shell (or the headless CLI) sends to a live session.
#[derive(Debug, Clone)]
pub enum FileCommand {
    /// Offer a local file to the peer.
    Send(PathBuf),
    /// Abandon transfer `id`, whether we are sending or receiving it.
    Cancel(u64),
}

/// Directory a receiving machine writes into: `~/Downloads/Frek Remote`, or the
/// configured override. The host's own filesystem, no sandbox games — a file
/// lands in exactly one directory and the name is reduced to a basename.
pub fn default_dir() -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    home.join("Downloads").join("Frek Remote")
}

/// Reduces a peer-supplied name to something safe to create in one directory:
/// no separators, no `..`, no leading dot, bounded length. Never returns empty.
pub fn sanitize_name(raw: &str) -> String {
    // Take the last path component of either convention, so a Windows peer's
    // `C:\Users\x\report.pdf` lands as `report.pdf`.
    let base = raw.rsplit(['/', '\\']).next().unwrap_or(raw);
    let cleaned: String = base.chars().map(|c| if c.is_control() || c == ':' || c == '\0' { '_' } else { c }).collect();
    let trimmed = cleaned.trim().trim_start_matches('.').trim();
    let mut name = if trimmed.is_empty() { "file".to_string() } else { trimmed.to_string() };
    if name.chars().count() > MAX_NAME_LEN {
        // Keep the extension: without it a downloaded file opens in nothing.
        let ext = Path::new(&name)
            .extension()
            .and_then(|e| e.to_str())
            .filter(|e| e.chars().count() < 16)
            .map(|e| format!(".{e}"))
            .unwrap_or_default();
        let budget = MAX_NAME_LEN.saturating_sub(ext.chars().count()).max(1);
        let stem: String = name.chars().take(budget).collect();
        name = format!("{stem}{ext}");
    }
    // `.` and `..` are not file names.
    if name == "." || name == ".." {
        return "file".to_string();
    }
    name
}

/// `name.ext`, then `name (1).ext`, and so on: a second transfer of the same
/// name must never overwrite the first one the user already has.
fn unique_path(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let path = Path::new(name);
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or(name);
    let ext = path.extension().and_then(|s| s.to_str());
    for n in 1..10_000u32 {
        let candidate = match ext {
            Some(ext) => dir.join(format!("{stem} ({n}).{ext}")),
            None => dir.join(format!("{stem} ({n})")),
        };
        if !candidate.exists() {
            return candidate;
        }
    }
    dir.join(format!("{stem}-{}", std::process::id()))
}

/// The `.part` file a transfer writes into until it is complete.
fn part_path(final_path: &Path) -> PathBuf {
    let mut name = final_path.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(".part");
    final_path.with_file_name(name)
}

#[cfg(unix)]
fn free_bytes(dir: &Path) -> Option<u64> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let probe = if dir.exists() { dir.to_path_buf() } else { dir.parent()?.to_path_buf() };
    let c = CString::new(probe.as_os_str().as_bytes()).ok()?;
    // SAFETY: `c` is a valid NUL-terminated path and the struct is plain data.
    let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut stat) } != 0 {
        return None;
    }
    let block = if stat.f_frsize > 0 { stat.f_frsize as u64 } else { stat.f_bsize as u64 };
    Some(block.saturating_mul(stat.f_bavail as u64))
}

#[cfg(windows)]
fn free_bytes(dir: &Path) -> Option<u64> {
    use std::os::windows::ffi::OsStrExt;
    use windows::Win32::Storage::FileSystem::GetDiskFreeSpaceExW;
    use windows::core::PCWSTR;

    // The probe must name a directory that exists: walk up until one does, so a
    // not-yet-created destination still reports the volume it will live on.
    let mut probe = dir;
    while !probe.exists() {
        probe = probe.parent()?;
    }
    let wide: Vec<u16> = probe.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    let mut free = 0u64;
    // SAFETY: `wide` is NUL-terminated and `free` outlives the call.
    unsafe { GetDiskFreeSpaceExW(PCWSTR(wide.as_ptr()), Some(&mut free), None, None) }.ok()?;
    Some(free)
}

/// Platforms with neither `statvfs` nor a Windows probe get no check: a full
/// disk then surfaces on the write itself, which the transfer reports as a disk
/// error. Visible, but later than a refusal.
#[cfg(not(any(unix, windows)))]
fn free_bytes(_dir: &Path) -> Option<u64> {
    None
}

/// Why a record could not be read. Truncation is separated out because it is
/// the difference between "the peer is gone" and "the peer sent garbage", and
/// the user is told which.
enum RecordError {
    Truncated,
    Io(String),
}

async fn write_record(send: &mut SendStream, body: &[u8]) -> Result<(), quinn::WriteError> {
    send.write_all(&(body.len() as u32).to_le_bytes()).await?;
    send.write_all(body).await
}

/// Reads one length-prefixed record. `Ok(None)` means the terminator (a
/// zero-length record): the sender finished cleanly.
async fn read_record(recv: &mut RecvStream, max: usize) -> Result<Option<Vec<u8>>, RecordError> {
    let mut len_buf = [0u8; 4];
    read_exact(recv, &mut len_buf).await?;
    let len = u32::from_le_bytes(len_buf) as usize;
    if len == 0 {
        return Ok(None);
    }
    if len > max {
        return Err(RecordError::Io("oversized record".to_string()));
    }
    let mut body = vec![0u8; len];
    read_exact(recv, &mut body).await?;
    Ok(Some(body))
}

async fn read_exact(recv: &mut RecvStream, buf: &mut [u8]) -> Result<(), RecordError> {
    match recv.read_exact(buf).await {
        Ok(()) => Ok(()),
        Err(quinn::ReadExactError::FinishedEarly(_)) => Err(RecordError::Truncated),
        Err(quinn::ReadExactError::ReadError(e)) => Err(RecordError::Io(e.to_string())),
    }
}

async fn write_verdict(send: &mut SendStream, code: u8, reason: &str) {
    let _ = send.write_all(&[code]).await;
    if !reason.is_empty() {
        let _ = write_record(send, reason.as_bytes()).await;
    }
    let _ = send.finish();
}

async fn read_verdict(recv: &mut RecvStream) -> Option<(u8, String)> {
    let mut code = [0u8; 1];
    match timeout(VERDICT_WAIT, recv.read_exact(&mut code)).await {
        Ok(Ok(())) => {}
        _ => return None,
    }
    let reason = match timeout(VERDICT_WAIT, read_record(recv, MAX_HEADER_RECORD)).await {
        Ok(Ok(Some(body))) => String::from_utf8_lossy(&body).into_owned(),
        _ => String::new(),
    };
    Some((code[0], reason))
}

/// Why a transfer did not finish. Every variant carries something a UI can
/// show, because a silent stop is the failure mode this unit exists to avoid.
#[derive(Debug)]
pub enum TransferError {
    Cancelled,
    PeerStopped(String),
    Rejected(String),
    Failed(String),
    Io(String),
}

impl TransferError {
    fn message(&self) -> String {
        match self {
            TransferError::Cancelled => "iptal edildi".to_string(),
            TransferError::PeerStopped(why) => format!("karşı taraf durdurdu: {why}"),
            TransferError::Rejected(why) => format!("karşı taraf reddetti: {why}"),
            TransferError::Failed(why) => why.clone(),
            TransferError::Io(e) => format!("disk hatası: {e}"),
        }
    }

    fn state(&self) -> FileState {
        match self {
            TransferError::Cancelled => FileState::Cancelled,
            TransferError::Rejected(_) => FileState::Rejected,
            _ => FileState::Failed,
        }
    }
}

/// One side's view of the session's transfers: what is running, where received
/// files go, and how progress is reported.
#[derive(Clone)]
pub struct FileManager {
    inner: Arc<Inner>,
}

struct Inner {
    ui: UiSink,
    role: SessionRole,
    sender: SecureSender,
    dir: PathBuf,
    /// The relay moves records only; a file offer there has to say so.
    relay: bool,
    open_tx: mpsc::Sender<crate::transport::FileOpenRequest>,
    accept: Mutex<Option<mpsc::Receiver<crate::transport::FileStream>>>,
    next_id: AtomicU64,
    active: Mutex<HashMap<u64, CancellationToken>>,
    stop: CancellationToken,
}

impl FileManager {
    pub fn new(
        mut streams: FileStreams,
        role: SessionRole,
        ui: UiSink,
        sender: SecureSender,
        dir: PathBuf,
        kind: crate::transport::LinkKind,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                ui,
                role,
                sender,
                dir,
                relay: kind == crate::transport::LinkKind::Relay,
                open_tx: streams.open_tx.clone(),
                accept: Mutex::new(streams.take_accept()),
                next_id: AtomicU64::new(1),
                active: Mutex::new(HashMap::new()),
                stop: CancellationToken::new(),
            }),
        }
    }

    /// Starts accepting inbound transfers and taking commands. Both tasks stop
    /// when the session calls [`FileManager::shutdown`], which releases the
    /// command receiver for the next session.
    pub fn start(&self, commands: Option<Arc<AsyncMutex<mpsc::Receiver<FileCommand>>>>) {
        let Some(mut accept_rx) = self.inner.accept.lock().ok().and_then(|mut slot| slot.take()) else {
            warn!("file streams were already taken");
            return;
        };
        let manager = self.clone();
        let stop = self.inner.stop.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = stop.cancelled() => break,
                    stream = accept_rx.recv() => match stream {
                        Some((send, recv)) => manager.spawn_receive(send, recv),
                        None => break,
                    }
                }
            }
        });
        let Some(commands) = commands else { return };
        let manager = self.clone();
        let stop = self.inner.stop.clone();
        tokio::spawn(async move {
            let mut commands = commands.lock().await;
            loop {
                tokio::select! {
                    _ = stop.cancelled() => break,
                    cmd = commands.recv() => match cmd {
                        Some(FileCommand::Send(path)) => manager.clone().send_file(path),
                        Some(FileCommand::Cancel(id)) => {
                            manager.cancel(id);
                            let sender = manager.inner.sender.clone();
                            tokio::spawn(async move {
                                let _ = sender.send(&WireMessage::FileCancel { id }).await;
                            });
                        }
                        None => break,
                    }
                }
            }
        });
    }

    /// The peer cancelled `id`: stop the local task without echoing it back.
    pub fn peer_cancelled(&self, id: u64) {
        let token = self.inner.active.lock().map(|map| map.get(&id).cloned()).ok().flatten();
        if let Some(token) = token {
            info!(id, "peer cancelled the transfer");
            token.cancel();
        } else {
            debug!(id, "cancel for an unknown transfer");
        }
    }

    /// Ends every transfer and stops the tasks; called when the session ends.
    pub fn shutdown(&self) {
        self.inner.stop.cancel();
        if let Ok(map) = self.inner.active.lock() {
            for token in map.values() {
                token.cancel();
            }
        }
    }

    fn cancel(&self, id: u64) {
        let token = self.inner.active.lock().ok().and_then(|map| map.get(&id).cloned());
        if let Some(token) = token {
            info!(id, "cancel requested");
            token.cancel();
        } else {
            debug!(id, "cancel for an unknown transfer");
        }
    }

    fn register(&self, id: u64) -> CancellationToken {
        let token = self.inner.stop.child_token();
        if let Ok(mut map) = self.inner.active.lock() {
            map.insert(id, token.clone());
        }
        token
    }

    /// Why no stream could be obtained. A relay session is a fact the user can
    /// act on; a closed session is simply over.
    fn no_stream_reason(&self) -> String {
        if self.inner.relay {
            "dosya aktarımı doğrudan bağlantı gerektirir (aktarma sunucusu dosya taşımaz)".to_string()
        } else {
            "oturum kapandı".to_string()
        }
    }

    fn unregister(&self, id: u64) {
        if let Ok(mut map) = self.inner.active.lock() {
            map.remove(&id);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn event(
        &self,
        id: u64,
        direction: FileDirection,
        name: String,
        bytes: u64,
        total: u64,
        state: FileState,
        path: Option<PathBuf>,
        reason: Option<String>,
    ) {
        self.inner.ui.event(UiEvent::File {
            role: self.inner.role,
            id,
            direction,
            name,
            bytes,
            total,
            state,
            path: path.map(|p| p.to_string_lossy().into_owned()),
            reason,
        });
    }

    /// Offers a local file to the peer.
    pub fn send_file(self, path: PathBuf) {
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let manager = self.clone();
        let reply = self.inner.open_tx.clone();
        tokio::spawn(async move {
            let name =
                path.file_name().and_then(|n| n.to_str()).map(sanitize_name).unwrap_or_else(|| "file".to_string());
            let size = match tokio::fs::metadata(&path).await {
                Ok(meta) if meta.is_file() => meta.len(),
                Ok(_) => {
                    manager.event(
                        id,
                        FileDirection::Send,
                        name,
                        file_total(&path),
                        0,
                        FileState::Failed,
                        Some(path.clone()),
                        Some("bu bir dosya değil".to_string()),
                    );
                    return;
                }
                Err(e) => {
                    manager.event(
                        id,
                        FileDirection::Send,
                        name,
                        0,
                        0,
                        FileState::Failed,
                        Some(path.clone()),
                        Some(format!("dosya açılamadı: {e}")),
                    );
                    return;
                }
            };
            if size > MAX_FILE_BYTES {
                manager.event(
                    id,
                    FileDirection::Send,
                    name,
                    size,
                    size,
                    FileState::Rejected,
                    Some(path.clone()),
                    Some(format!("dosya çok büyük ({} MiB üst sınır)", MAX_FILE_BYTES / (1024 * 1024))),
                );
                return;
            }
            let (tx, rx) = tokio::sync::oneshot::channel();
            if reply.send(tx).await.is_err() {
                // No stream to open: either this transport never had one (the
                // relay) or the session is already over.
                let reason = manager.no_stream_reason();
                manager.event(
                    id,
                    FileDirection::Send,
                    name,
                    size,
                    size,
                    FileState::Failed,
                    Some(path.clone()),
                    Some(reason),
                );
                return;
            }
            let streams = match timeout(OPEN_WAIT, rx).await {
                Ok(Ok(Some(streams))) => streams,
                Ok(Ok(None)) | Ok(Err(_)) | Err(_) => {
                    let reason = manager.no_stream_reason();
                    manager.event(
                        id,
                        FileDirection::Send,
                        name,
                        size,
                        size,
                        FileState::Failed,
                        Some(path.clone()),
                        Some(reason),
                    );
                    return;
                }
            };
            manager.run_send(id, path, name, size, streams).await;
        });
    }

    async fn run_send(&self, id: u64, path: PathBuf, name: String, size: u64, streams: (SendStream, RecvStream)) {
        let token = self.register(id);
        let (mut send, mut recv) = streams;
        let result = send_body(&mut send, &mut recv, &path, id, size, &token, |bytes| {
            self.event(
                id,
                FileDirection::Send,
                name.clone(),
                bytes,
                size,
                FileState::Transferring,
                Some(path.clone()),
                None,
            );
        })
        .await;
        let (state, reason, bytes) = match result {
            Ok(bytes) => (FileState::Done, None, bytes),
            Err(e) => (e.state(), Some(e.message()), 0),
        };
        if let Some(reason) = &reason {
            warn!(id, name = %name, %reason, "file send did not finish");
        } else {
            info!(id, name = %name, bytes = size, "file sent");
        }
        let total = if state == FileState::Done { size } else { bytes };
        self.event(id, FileDirection::Send, name, total, size, state, Some(path), reason);
        self.unregister(id);
    }

    fn spawn_receive(&self, mut send: SendStream, mut recv: RecvStream) {
        let manager = self.clone();
        tokio::spawn(async move {
            let header = match timeout(OPEN_WAIT, read_record(&mut recv, MAX_HEADER_RECORD)).await {
                Ok(Ok(Some(body))) => match decode_binary::<FileHeader>(&body) {
                    Ok(h) => h,
                    Err(e) => {
                        debug!(error = %e, "undecodable file header");
                        write_verdict(&mut send, VERDICT_FAILED, "bozuk dosya başlığı").await;
                        return;
                    }
                },
                _ => {
                    debug!("file stream opened without a header");
                    write_verdict(&mut send, VERDICT_FAILED, "başlık okunamadı").await;
                    return;
                }
            };
            let name = sanitize_name(&header.name);
            if header.size > MAX_FILE_BYTES {
                let reason = format!(
                    "dosya çok büyük: {} MiB (üst sınır {} MiB)",
                    header.size / (1024 * 1024),
                    MAX_FILE_BYTES / (1024 * 1024)
                );
                manager.event(
                    header.id,
                    FileDirection::Receive,
                    name.clone(),
                    header.size,
                    header.size,
                    FileState::Rejected,
                    None,
                    Some(reason.clone()),
                );
                write_verdict(&mut send, VERDICT_REJECTED, &reason).await;
                return;
            }
            let dir = manager.inner.dir.clone();
            if tokio::fs::create_dir_all(&dir).await.is_err() {
                let reason = format!("hedef klasör oluşturulamadı: {}", dir.display());
                manager.event(
                    header.id,
                    FileDirection::Receive,
                    name.clone(),
                    header.size,
                    header.size,
                    FileState::Failed,
                    None,
                    Some(reason.clone()),
                );
                write_verdict(&mut send, VERDICT_REJECTED, &reason).await;
                return;
            }
            // Refuse before writing anything when the disk cannot hold it.
            if let Some(free) = free_bytes(&dir)
                && free < header.size + MIN_FREE_BYTES
            {
                let reason = format!(
                    "diskte yeterli yer yok: {} MiB boş, {} MiB gerekli",
                    free / (1024 * 1024),
                    (header.size + MIN_FREE_BYTES) / (1024 * 1024)
                );
                manager.event(
                    header.id,
                    FileDirection::Receive,
                    name.clone(),
                    header.size,
                    header.size,
                    FileState::Rejected,
                    None,
                    Some(reason.clone()),
                );
                write_verdict(&mut send, VERDICT_REJECTED, &reason).await;
                return;
            }

            let final_path = unique_path(&dir, &name);
            let part = part_path(&final_path);
            let mut file = match tokio::fs::File::create(&part).await {
                Ok(f) => f,
                Err(e) => {
                    let reason = format!("dosya oluşturulamadı: {e}");
                    manager.event(
                        header.id,
                        FileDirection::Receive,
                        name.clone(),
                        header.size,
                        header.size,
                        FileState::Failed,
                        None,
                        Some(reason.clone()),
                    );
                    write_verdict(&mut send, VERDICT_REJECTED, &reason).await;
                    return;
                }
            };

            let id = header.id;
            let token = manager.register(id);
            let result = receive_body(&mut recv, &mut file, header.size, &token, |bytes| {
                manager.event(
                    id,
                    FileDirection::Receive,
                    name.clone(),
                    bytes,
                    header.size,
                    FileState::Transferring,
                    Some(part.clone()),
                    None,
                );
            })
            .await;
            drop(file);

            match result {
                Ok(bytes) => match tokio::fs::rename(&part, &final_path).await {
                    Ok(()) => {
                        info!(id, name = %name, bytes, "file received");
                        manager.event(
                            id,
                            FileDirection::Receive,
                            name,
                            bytes,
                            header.size,
                            FileState::Done,
                            Some(final_path.clone()),
                            None,
                        );
                        write_verdict(&mut send, VERDICT_OK, "").await;
                    }
                    Err(e) => {
                        let _ = tokio::fs::remove_file(&part).await;
                        let reason = format!("dosya taşınamadı: {e}");
                        manager.event(
                            id,
                            FileDirection::Receive,
                            name,
                            bytes,
                            header.size,
                            FileState::Failed,
                            None,
                            Some(reason.clone()),
                        );
                        write_verdict(&mut send, VERDICT_FAILED, &reason).await;
                    }
                },
                Err(e) => {
                    // Never leave a partial file behind: a `.part` that outlives
                    // the session looks like a finished download to the user.
                    let _ = tokio::fs::remove_file(&part).await;
                    let reason = e.message();
                    warn!(id, name = %name, %reason, "file receive did not finish");
                    manager.event(
                        id,
                        FileDirection::Receive,
                        name,
                        header.size,
                        header.size,
                        e.state(),
                        None,
                        Some(reason.clone()),
                    );
                    let code = match e.state() {
                        FileState::Cancelled => VERDICT_FAILED,
                        _ => VERDICT_FAILED,
                    };
                    write_verdict(&mut send, code, &reason).await;
                }
            }
            manager.unregister(id);
        });
    }
}

fn file_total(path: &Path) -> u64 {
    std::fs::metadata(path).map(|m| m.len()).unwrap_or(0)
}

/// Writes the header, then the file in chunks, then the terminator, and finally
/// reads the receiver's verdict. Progress is reported through `progress` with at
/// most one call per [`PROGRESS_STEP`] and [`PROGRESS_INTERVAL`].
async fn send_body(
    send: &mut SendStream,
    recv: &mut RecvStream,
    path: &Path,
    id: u64,
    size: u64,
    token: &CancellationToken,
    mut progress: impl FnMut(u64),
) -> Result<u64, TransferError> {
    let mut file = tokio::fs::File::open(path).await.map_err(|e| TransferError::Io(e.to_string()))?;
    let header = FileHeader { id, name: path.file_name().and_then(|n| n.to_str()).unwrap_or("file").to_string(), size };
    let body = encode_binary(&header).map_err(|_| TransferError::Failed("başlık kodlanamadı".to_string()))?;
    write_record(send, &body).await.map_err(|e| TransferError::PeerStopped(e.to_string()))?;

    let mut buf = vec![0u8; CHUNK];
    let mut sent = 0u64;
    let mut last_sent = 0u64;
    let mut last_progress = Instant::now();
    progress(0);
    loop {
        if token.is_cancelled() {
            let _ = send.reset(quinn::VarInt::from_u32(0));
            return Err(TransferError::Cancelled);
        }
        let n = match file.read(&mut buf).await {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) => return Err(TransferError::Io(e.to_string())),
        };
        // A write error here is how a peer that refused or cancelled shows up:
        // the stream was stopped underneath us.
        write_record(send, &buf[..n]).await.map_err(|e| TransferError::PeerStopped(e.to_string()))?;
        sent += n as u64;
        if sent >= size {
            break;
        }
        if should_report(sent, &mut last_sent, &mut last_progress) {
            progress(sent);
        }
    }
    if sent != size {
        // The file changed size under us; do not pretend it was delivered.
        let _ = send.reset(quinn::VarInt::from_u32(0));
        return Err(TransferError::Failed(format!("dosya değişti: {sent} / {size} bayt okundu")));
    }
    // Zero-length record: the receiver treats this as a clean end.
    send.write_all(&0u32.to_le_bytes()).await.map_err(|e| TransferError::PeerStopped(e.to_string()))?;
    send.finish().map_err(|e| TransferError::PeerStopped(e.to_string()))?;
    match read_verdict(recv).await {
        Some((VERDICT_OK, _)) => Ok(sent),
        Some((code, reason)) => Err(match code {
            VERDICT_REJECTED => TransferError::Rejected(reason),
            _ => {
                TransferError::Failed(if reason.is_empty() { "karşı taraf kaydedemedi".to_string() } else { reason })
            }
        }),
        None => Err(TransferError::Failed("karşı taraftan onay gelmedi".to_string())),
    }
}

/// Progress is coarse on purpose: every 256 KiB, and never more than ten times
/// a second. The UI needs a moving bar, not a per-chunk feed.
fn should_report(total: u64, last_total: &mut u64, last_at: &mut Instant) -> bool {
    let stepped = total.saturating_sub(*last_total) >= PROGRESS_STEP;
    if stepped || last_at.elapsed() >= PROGRESS_INTERVAL {
        *last_total = total;
        *last_at = Instant::now();
        return true;
    }
    false
}

/// Reads chunks into `file` until the terminator. A stream that ends without one
/// is a truncation: the sender died, and a short file must never be renamed into
/// place.
async fn receive_body(
    recv: &mut RecvStream,
    file: &mut tokio::fs::File,
    expected: u64,
    token: &CancellationToken,
    mut progress: impl FnMut(u64),
) -> Result<u64, TransferError> {
    let mut got = 0u64;
    let mut last_got = 0u64;
    let mut last_progress = Instant::now();
    progress(0);
    loop {
        if token.is_cancelled() {
            let _ = recv.stop(quinn::VarInt::from_u32(0));
            return Err(TransferError::Cancelled);
        }
        let record = match read_record(recv, CHUNK).await {
            Ok(record) => record,
            Err(RecordError::Truncated) => {
                return Err(TransferError::Failed(format!("aktarım kesildi: {got} / {expected} bayt alındı")));
            }
            Err(RecordError::Io(why)) => return Err(TransferError::Io(why)),
        };
        let Some(body) = record else { break };
        file.write_all(&body).await.map_err(|e| TransferError::Io(e.to_string()))?;
        got += body.len() as u64;
        if should_report(got, &mut last_got, &mut last_progress) {
            progress(got);
        }
    }
    if got != expected {
        return Err(TransferError::Failed(format!("aktarım kesildi: {got} / {expected} bayt alındı")));
    }
    file.flush().await.map_err(|e| TransferError::Io(e.to_string()))?;
    file.sync_all().await.map_err(|e| TransferError::Io(e.to_string()))?;
    Ok(got)
}

/// Keeps `Path`'s unused-import warning away on platforms without the free-space
/// probe, and gives the directory check one name.
pub fn is_plain_name(name: &str) -> bool {
    Path::new(name).components().all(|c| matches!(c, Component::Normal(_)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::LinkKind;
    use remoti_proto::peer::VideoCodec;

    /// End-to-end over a real QUIC session: one file, both managers wired the way a
    /// session wires them, compared byte for byte afterwards.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn a_file_crosses_the_session_byte_for_byte() {
        use std::time::Duration;

        let (mut viewer_link, mut host_link, _host) = connected_pair().await;
        let src_dir = scratch("src");
        let dst_dir = scratch("dst");
        let src = src_dir.join("holiday.mov");
        let payload: Vec<u8> = (0..1_048_576u32).map(|i| (i % 251) as u8).collect();
        std::fs::write(&src, &payload).unwrap();

        let (host_ui, mut host_out) = crate::ipc::ui_channel();
        let host_files = host_link.files.take().unwrap();
        let host_sender = host_link.sender.clone();
        let host_manager =
            FileManager::new(host_files, SessionRole::Host, host_ui, host_sender, dst_dir.clone(), LinkKind::Quic);
        host_manager.start(None);

        let (viewer_ui, _viewer_out) = crate::ipc::ui_channel();
        let viewer_files = viewer_link.files.take().unwrap();
        let viewer_sender = viewer_link.sender.clone();
        let viewer_manager =
            FileManager::new(viewer_files, SessionRole::Viewer, viewer_ui, viewer_sender, scratch("v"), LinkKind::Quic);
        viewer_manager.start(None);
        viewer_manager.send_file(src.clone());

        let landed = timeout(Duration::from_secs(30), async {
            loop {
                match host_out.events.recv().await {
                    Some(UiEvent::File { state: FileState::Done, path: Some(path), .. }) => return path,
                    Some(UiEvent::File { state: FileState::Failed | FileState::Rejected, reason, .. }) => {
                        panic!("transfer failed: {reason:?}")
                    }
                    Some(_) | None => continue,
                }
            }
        })
        .await
        .expect("transfer did not finish");

        let stored = std::fs::read(&landed).unwrap();
        assert_eq!(stored.len(), payload.len(), "byte count differs");
        assert!(stored == payload, "content differs");
        assert_eq!(Path::new(&landed).file_name().unwrap(), "holiday.mov");
        assert!(!part_path(Path::new(&landed)).exists(), "a .part file survived");
        let _ = std::fs::remove_dir_all(&src_dir);
        let _ = std::fs::remove_dir_all(&dst_dir);
    }

    /// A heading-sized file cancelled mid-flight stops the sender and leaves no
    /// partial file, which is the failure the user must never see as a download.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn a_cancel_stops_the_transfer_and_leaves_nothing_behind() {
        use std::time::Duration;

        let (mut viewer_link, mut host_link, _host) = connected_pair().await;
        let src_dir = scratch("cancel-src");
        let dst_dir = scratch("cancel-dst");
        let src = src_dir.join("big.bin");
        // Large enough that it cannot finish before the cancel lands.
        let payload = vec![7u8; 96 * 1024 * 1024];
        std::fs::write(&src, &payload).unwrap();

        let (host_ui, mut host_out) = crate::ipc::ui_channel();
        let host_files = host_link.files.take().unwrap();
        let host_sender = host_link.sender.clone();
        let host_manager =
            FileManager::new(host_files, SessionRole::Host, host_ui, host_sender, dst_dir.clone(), LinkKind::Quic);
        host_manager.start(None);
        let host_cancel = host_manager.clone();

        let (viewer_ui, mut viewer_out) = crate::ipc::ui_channel();
        let viewer_files = viewer_link.files.take().unwrap();
        let viewer_sender = viewer_link.sender.clone();
        let viewer_manager =
            FileManager::new(viewer_files, SessionRole::Viewer, viewer_ui, viewer_sender, scratch("v"), LinkKind::Quic);
        viewer_manager.start(None);
        viewer_manager.send_file(src.clone());

        // Cancel as soon as the receiver has started writing.
        let id = timeout(Duration::from_secs(20), async {
            loop {
                match host_out.events.recv().await {
                    Some(UiEvent::File { id, state: FileState::Transferring, .. }) => return id,
                    Some(_) | None => continue,
                }
            }
        })
        .await
        .expect("transfer never started");
        host_cancel.cancel(id);

        let (state, reason) = timeout(Duration::from_secs(20), async {
            loop {
                match host_out.events.recv().await {
                    Some(UiEvent::File { state, reason, .. })
                        if matches!(state, FileState::Cancelled | FileState::Failed | FileState::Rejected) =>
                    {
                        return (state, reason);
                    }
                    Some(_) | None => continue,
                }
            }
        })
        .await
        .expect("no verdict after cancel");
        assert_eq!(state, FileState::Cancelled, "reason: {reason:?}");

        // The sender must stop too: a cancelled transfer that keeps pushing bytes
        // is the failure this proves against.
        let sender_state = timeout(Duration::from_secs(20), async {
            loop {
                match viewer_out.events.recv().await {
                    Some(UiEvent::File { state, .. })
                        if matches!(
                            state,
                            FileState::Cancelled | FileState::Failed | FileState::Rejected | FileState::Done
                        ) =>
                    {
                        return state;
                    }
                    Some(_) | None => continue,
                }
            }
        })
        .await
        .expect("the sender never stopped");
        assert_ne!(sender_state, FileState::Done, "a cancelled transfer must not report success");

        // Give the receive path a moment to clean up, then assert the disk is clear.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let leftovers: Vec<_> = std::fs::read_dir(&dst_dir)
            .map(|d| d.filter_map(|e| e.ok()).map(|e| e.file_name()).collect())
            .unwrap_or_default();
        assert!(leftovers.is_empty(), "a cancelled transfer left {leftovers:?}");
        let _ = std::fs::remove_dir_all(&src_dir);
        let _ = std::fs::remove_dir_all(&dst_dir);
    }

    /// The receiver refuses an oversized offer before writing a byte, and the sender
    /// learns the reason from the verdict instead of a stalled progress bar.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn an_oversized_offer_is_refused_with_a_reason() {
        use std::time::Duration;

        let (mut viewer_link, mut host_link, _host) = connected_pair().await;
        let dst_dir = scratch("refuse-dst");

        let (host_ui, mut host_out) = crate::ipc::ui_channel();
        let host_files = host_link.files.take().unwrap();
        let host_sender = host_link.sender.clone();
        let host_manager =
            FileManager::new(host_files, SessionRole::Host, host_ui, host_sender, dst_dir.clone(), LinkKind::Quic);
        host_manager.start(None);

        // Ask the transport for a stream exactly as the sender does, then claim a
        // file far past the cap.
        let (tx, rx) = tokio::sync::oneshot::channel();
        let files = viewer_link.files.take().unwrap();
        files.open_tx.send(tx).await.unwrap();
        let (mut send, mut recv) = timeout(Duration::from_secs(5), rx).await.unwrap().unwrap().unwrap();
        let header = FileHeader { id: 99, name: "huge.iso".into(), size: MAX_FILE_BYTES + 1 };
        write_record(&mut send, &encode_binary(&header).unwrap()).await.unwrap();
        // The receiver may stop the stream the instant it refuses, which turns
        // any further write into `Stopped`. Only the verdict proves anything,
        // and requiring this write to land made the test a scheduler race.
        let _ = send.write_all(&0u32.to_le_bytes()).await;

        let (code, reason) = read_verdict(&mut recv).await.expect("no verdict from the receiver");
        assert_eq!(code, VERDICT_REJECTED);
        assert!(reason.contains("çok büyük"), "reason was {reason:?}");

        let event = timeout(Duration::from_secs(5), async {
            loop {
                match host_out.events.recv().await {
                    Some(UiEvent::File { state: FileState::Rejected, reason, .. }) => return reason,
                    Some(_) | None => continue,
                }
            }
        })
        .await
        .expect("refusal was not reported to the UI");
        assert!(event.unwrap_or_default().contains("çok büyük"));
        assert!(!std::fs::read_dir(&dst_dir).map(|mut d| d.next().is_some()).unwrap_or(false));
        let _ = std::fs::remove_dir_all(&dst_dir);
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("remoti-ft-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A real QUIC session between two in-process peers, with key confirmation, so
    /// the file path is exercised exactly as a session exercises it.
    async fn connected_pair()
    -> (crate::transport::SecureLink, crate::transport::SecureLink, tokio::task::JoinHandle<()>) {
        use crate::network::{HostCertificate, QuicHost, bind_udp, connect_viewer};
        use remoti_proto::peer::{Candidate, CandidateKind};
        use std::sync::Arc;
        use std::time::Duration;

        let _ = rustls::crypto::ring::default_provider().install_default();
        let host_sockets = bind_udp(0).await.unwrap();
        let port = host_sockets.v4.as_ref().unwrap().local_addr().unwrap().port();
        let cert = HostCertificate::generate().unwrap();
        let host = QuicHost::new(host_sockets, &cert, &[]).unwrap();
        let targets = [Candidate { addr: format!("127.0.0.1:{port}").parse().unwrap(), kind: CandidateKind::Host }];
        let accept = tokio::spawn(async move { host.accept(Duration::from_secs(10)).await });
        let viewer_raw = timeout(
            Duration::from_secs(10),
            connect_viewer(bind_udp(0).await.unwrap(), &targets, cert.sha256, Duration::from_secs(10)),
        )
        .await
        .unwrap()
        .unwrap();
        let host_raw = accept.await.unwrap().unwrap();

        // Real key material from the real handshake: the file path must be exercised
        // by the same crypto a session uses, not a test-only shortcut.
        use crate::handshake::{ViewerHandshake, host_respond};
        use remoti_proto::peer::Capabilities;
        use remoti_proto::signaling::{DeviceId, SessionId};
        let rng = ring::rand::SystemRandom::new();
        let session = SessionId::from_random([0x2au8; 16]);
        let viewer_id = DeviceId::try_from("123456789".to_string()).unwrap();
        let host_id = DeviceId::try_from("987654321".to_string()).unwrap();
        let caps = Capabilities {
            codecs: vec![VideoCodec::H264],
            max_width: 1920,
            max_height: 1080,
            max_fps: 60,
            relay_audio: false,
        };
        let (viewer_handshake, offer) =
            ViewerHandshake::start(&rng, session.clone(), viewer_id, host_id.clone(), "PW234567", vec![], caps)
                .unwrap();
        let (answer, host_secrets) =
            host_respond(&rng, &session, &host_id, "PW234567", &offer, vec![], cert.sha256, VideoCodec::H264).unwrap();
        let viewer_secrets = viewer_handshake.finish(&answer).unwrap();
        let host_secrets = Arc::new(host_secrets);
        let viewer_secrets = Arc::new(viewer_secrets);
        // Both sides must confirm at the same time: each waits for the other's tag.
        let (host_link, viewer_link) = timeout(Duration::from_secs(10), async {
            tokio::join!(
                crate::transport::SecureLink::establish(host_raw, host_secrets, Duration::from_secs(5)),
                crate::transport::SecureLink::establish(viewer_raw, viewer_secrets, Duration::from_secs(5)),
            )
        })
        .await
        .unwrap();
        let (host_link, viewer_link) = (host_link.unwrap(), viewer_link.unwrap());
        (viewer_link, host_link, tokio::spawn(async {}))
    }

    #[test]
    fn names_reduce_to_a_basename() {
        assert_eq!(sanitize_name("report.pdf"), "report.pdf");
        assert_eq!(sanitize_name("../../etc/passwd"), "passwd");
        assert_eq!(sanitize_name("C:\\Users\\x\\photo.jpg"), "photo.jpg");
        assert_eq!(sanitize_name("/tmp/dir/file.tar.gz"), "file.tar.gz");
        assert_eq!(sanitize_name(".hidden"), "hidden");
        assert_eq!(sanitize_name("."), "file");
        assert_eq!(sanitize_name(".."), "file");
        assert_eq!(sanitize_name(""), "file");
        assert_eq!(sanitize_name("a\u{0}b"), "a_b");
    }

    #[test]
    fn long_names_keep_their_extension() {
        let long = format!("{}.mov", "x".repeat(300));
        let name = sanitize_name(&long);
        assert_eq!(name.chars().count(), MAX_NAME_LEN);
        assert!(name.ends_with(".mov"), "{name}");
        assert!(name.contains("xxx.mov"), "extension survives truncation: {name}");
    }

    #[test]
    fn every_sanitized_name_is_one_component() {
        for raw in ["../../x", "a/b/c", "C:\\x\\y", "..\\..\\win", "nested/dir/"] {
            assert!(is_plain_name(&sanitize_name(raw)), "{raw}");
        }
    }

    #[test]
    fn duplicate_names_do_not_overwrite() {
        let dir = std::env::temp_dir().join(format!("remoti-ft-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let first = unique_path(&dir, "notes.txt");
        std::fs::write(&first, b"x").unwrap();
        let second = unique_path(&dir, "notes.txt");
        assert_eq!(second.file_name().unwrap(), "notes (1).txt");
        std::fs::write(&second, b"y").unwrap();
        let third = unique_path(&dir, "notes.txt");
        assert_eq!(third.file_name().unwrap(), "notes (2).txt");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn part_files_keep_the_extension_visible() {
        assert_eq!(part_path(Path::new("/tmp/movie.mp4")), PathBuf::from("/tmp/movie.mp4.part"));
    }

    #[test]
    fn free_space_is_reported_for_an_existing_directory() {
        // The probe is the only thing standing between a 500 MiB offer and a
        // full disk, so it must actually answer on this platform.
        #[cfg(unix)]
        assert!(free_bytes(&std::env::temp_dir()).is_some());
    }
}
