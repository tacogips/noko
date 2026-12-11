//! Cancellable, bounded supervision of host services.
use crate::error::HostPathError;
use noko_redact::Redactor;
use std::{
    collections::HashMap,
    future::Future,
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::PathBuf,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    task::{AbortHandle, JoinSet},
    time::timeout,
};
use tokio_util::sync::CancellationToken;

pub type BoxFuture<T> = Pin<Box<dyn Future<Output = T> + Send + 'static>>;
pub type TaskFactory = Arc<dyn Fn() -> BoxFuture<Result<(), String>> + Send + Sync>;
struct AbortOnDrop(AbortHandle);
impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RestartPolicy {
    Never,
    OnFailure,
    Always,
}
const MAX_LOG_BYTES: u64 = 16 * 1024 * 1024;
const MAX_EVENT_FIELD_BYTES: usize = 4096;
fn bounded_field(value: &str) -> &str {
    let mut end = value.len().min(MAX_EVENT_FIELD_BYTES);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    &value[..end]
}
struct Log {
    root: noko_fsafe::Root,
    directory: PathBuf,
    lock: noko_flock::LockFile,
    redactor: Redactor,
    failures: Arc<AtomicUsize>,
}
impl Log {
    fn event(&mut self, name: &str, event: &str, detail: Option<&str>) {
        let name = self.redactor.redact_str(name);
        let detail = detail.map(|value| self.redactor.redact_str(value));
        let value = serde_json::json!({"name": bounded_field(&name), "event": event, "detail": detail.as_deref().map(bounded_field)});
        let result = (|| -> Result<(), Box<dyn std::error::Error>> {
            let mut line = serde_json::to_vec(&value)?;
            line.push(b'\n');
            if line.len() as u64 > MAX_LOG_BYTES {
                return Err(std::io::Error::other("log event exceeds limit").into());
            }
            self.lock.lock(noko_flock::LockMode::Exclusive)?;
            let result = (|| -> Result<(), Box<dyn std::error::Error>> {
                if self.root.stat_at("supervisor.jsonl").is_ok_and(|stat| {
                    stat.info.size.saturating_add(line.len() as u64) > MAX_LOG_BYTES
                }) {
                    match self.root.remove_file("supervisor.jsonl.1") {
                        Ok(()) => {}
                        Err(noko_fsafe::FsafeError::Io { source, .. })
                            if source.kind() == std::io::ErrorKind::NotFound => {}
                        Err(e) => return Err(e.into()),
                    }
                    self.root
                        .rename_at("supervisor.jsonl", "supervisor.jsonl.1")?;
                }
                let (_created, _) = self.root.open_lock_file("supervisor.jsonl", 0o600)?;
                let pinned = match self
                    .root
                    .open_private_writable_descriptor("supervisor.jsonl")
                {
                    Ok(fd) => fd,
                    Err(_) => {
                        // Quarantine an insecure inode while holding the cross-process lock.
                        match self.root.remove_file("supervisor.jsonl.1") {
                            Ok(()) => {}
                            Err(noko_fsafe::FsafeError::Io { source, .. })
                                if source.kind() == std::io::ErrorKind::NotFound => {}
                            Err(error) => return Err(error.into()),
                        }
                        self.root
                            .rename_at("supervisor.jsonl", "supervisor.jsonl.1")?;
                        self.root.open_lock_file("supervisor.jsonl", 0o600)?;
                        self.root
                            .open_private_writable_descriptor("supervisor.jsonl")?
                    }
                };
                let pinned = std::fs::File::from(pinned);
                let mut file = std::fs::OpenOptions::new()
                    .append(true)
                    .custom_flags(libc::O_NOFOLLOW)
                    .open(self.directory.join("supervisor.jsonl"))?;
                let expected = pinned.metadata()?;
                let actual = file.metadata()?;
                if expected.dev() != actual.dev() || expected.ino() != actual.ino() {
                    return Err(std::io::Error::other("log identity changed").into());
                }
                if file.write(&line)? != line.len() {
                    return Err(std::io::Error::from(std::io::ErrorKind::WriteZero).into());
                }
                Ok(())
            })();
            self.lock.unlock()?;
            result
        })();
        if result.is_err() {
            self.failures.fetch_add(1, Ordering::Relaxed);
        }
    }
}
pub struct Supervisor {
    tasks: JoinSet<()>,
    cancel: CancellationToken,
    handles: HashMap<String, (CancellationToken, AbortHandle)>,
    log: Arc<Mutex<Log>>,
    failures: Arc<AtomicUsize>,
}
impl Supervisor {
    pub fn new(logs_dir: PathBuf, redactor: Redactor) -> Result<Self, HostPathError> {
        noko_fsafe::ensure_private_dir(&logs_dir, &Default::default())?;
        let root = noko_fsafe::Root::open(&logs_dir, true, None)?;
        let (file, _) = root.open_lock_file("supervisor.lock", 0o600)?;
        let lock = noko_flock::LockFile::from_file(file);
        let failures = Arc::new(AtomicUsize::new(0));
        Ok(Self {
            tasks: JoinSet::new(),
            cancel: CancellationToken::new(),
            handles: HashMap::new(),
            log: Arc::new(Mutex::new(Log {
                root,
                directory: logs_dir,
                lock,
                redactor,
                failures: Arc::clone(&failures),
            })),
            failures,
        })
    }
    pub fn log_failures(&self) -> usize {
        self.failures.load(Ordering::Relaxed)
    }
    pub fn spawn(&mut self, name: &str, policy: RestartPolicy, factory: TaskFactory) {
        if self.handles.contains_key(name) || self.cancel.is_cancelled() {
            return;
        }
        let token = self.cancel.child_token();
        let child = token.clone();
        let name_owned = name.to_owned();
        let log = Arc::clone(&self.log);
        let handle = self.tasks.spawn(async move {
            let mut delay = Duration::from_secs(1);
            loop {
                tokio::select! { biased;
                    () = child.cancelled() => break,
                    () = event(&log, &name_owned, "started", None) => {},
                }
                let factory = Arc::clone(&factory);
                let mut running = tokio::spawn(async move { factory().await });
                let _abort_on_drop = AbortOnDrop(running.abort_handle());
                let result = tokio::select! { biased;
                    () = child.cancelled() => { running.abort(); let _ = running.await; event(&log, &name_owned, "exited", None).await; break; },
                    result = &mut running => match result { Ok(result) => result, Err(_) => Err("factory panicked".to_owned()) }
                };
                event(&log, &name_owned, "exited", result.as_ref().err().map(String::as_str)).await;
                if child.is_cancelled() || policy == RestartPolicy::Never || (policy == RestartPolicy::OnFailure && result.is_ok()) { break; }
                tokio::select! { biased; () = child.cancelled() => break, () = tokio::time::sleep(delay) => {} }
                if child.is_cancelled() { break; }
                event(&log, &name_owned, "restarted", None).await;
                delay = (delay * 2).min(Duration::from_secs(60));
            }
        });
        self.handles.insert(name.to_owned(), (token, handle));
    }
    pub fn disable(&mut self, name: &str) {
        if let Some((token, _)) = self.handles.get(name) {
            let token = token.clone();
            let log = Arc::clone(&self.log);
            let name = name.to_owned();
            token.cancel();
            self.tasks.spawn(async move {
                event(&log, &name, "disabled", None).await;
            });
        }
    }
    pub async fn shutdown(&mut self, grace: Duration) {
        self.cancel.cancel();
        if timeout(grace, async {
            while self.tasks.join_next().await.is_some() {}
        })
        .await
        .is_err()
        {
            let log_deadline = tokio::time::Instant::now() + Duration::from_millis(10);
            for (name, (_, handle)) in &self.handles {
                if !handle.is_finished() {
                    let _ = tokio::time::timeout_at(
                        log_deadline,
                        event(&self.log, name, "aborted", None),
                    )
                    .await;
                }
            }
            self.tasks.abort_all();
            while self.tasks.join_next().await.is_some() {}
        }
    }
}
async fn event(log: &Arc<Mutex<Log>>, name: &str, kind: &str, detail: Option<&str>) {
    let log = Arc::clone(log);
    let name = name.to_owned();
    let kind = kind.to_owned();
    let detail = detail.map(str::to_owned);
    let _ = tokio::task::spawn_blocking(move || {
        if let Ok(mut log) = log.lock() {
            log.event(&name, &kind, detail.as_deref());
        }
    })
    .await;
}
