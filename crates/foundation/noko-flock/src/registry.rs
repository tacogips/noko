use crate::{FlockError, LockFile, LockMode};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

/// The path identifying a registry lock.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LockKey(PathBuf);
impl LockKey {
    /// Construct a key from a path.
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self(path.into())
    }
    /// Return the lock file path.
    pub fn path(&self) -> &Path {
        &self.0
    }
}
#[derive(Debug)]
struct Entry {
    mode: LockMode,
    _file: LockFile,
    holders: HashMap<u64, usize>,
}
#[derive(Debug, Default)]
struct State {
    entries: HashMap<LockKey, Entry>,
    next: u64,
}
#[derive(Debug, Default)]
struct Inner {
    state: Mutex<State>,
    notify: Notify,
}
/// Capability identifying an active holder in one registry.
#[derive(Debug, Clone)]
pub struct HeldToken {
    registry: Weak<Inner>,
    key: LockKey,
    holder: u64,
}
/// An acquired lock; releasing the last guard releases its OS lock.
#[derive(Debug)]
pub struct LockGuard {
    registry: Arc<Inner>,
    token: HeldToken,
    mode: LockMode,
}
impl LockGuard {
    /// Return a capability for re-entry while this holder remains active.
    pub fn token(&self) -> HeldToken {
        self.token.clone()
    }
    /// Return the mode acquired by this guard.
    pub fn mode(&self) -> LockMode {
        self.mode
    }
    /// Return the key acquired by this guard.
    pub fn key(&self) -> &LockKey {
        &self.token.key
    }
}
impl Drop for LockGuard {
    fn drop(&mut self) {
        let mut state = self
            .registry
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = state.entries.get_mut(&self.token.key) {
            if let Some(depth) = entry.holders.get_mut(&self.token.holder) {
                *depth -= 1;
                if *depth == 0 {
                    entry.holders.remove(&self.token.holder);
                }
            }
            if entry.holders.is_empty() {
                state.entries.remove(&self.token.key);
            }
        }
        drop(state);
        self.registry.notify.notify_waiters();
    }
}
/// Explicitly injected registry of re-entrant lock holders.
#[derive(Debug, Clone, Default)]
pub struct LockRegistry {
    inner: Arc<Inner>,
}
impl LockRegistry {
    /// Create an independent registry.
    pub fn new() -> Self {
        Self::default()
    }
    /// Attempt to acquire a registry lock without blocking on the OS lock.
    pub fn try_acquire(
        &self,
        key: LockKey,
        mode: LockMode,
        held: Option<&HeldToken>,
    ) -> Result<Option<LockGuard>, FlockError> {
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(token) = held
            && (!token.registry.ptr_eq(&Arc::downgrade(&self.inner))
                || token.key != key
                || !state
                    .entries
                    .get(&key)
                    .is_some_and(|e| e.holders.contains_key(&token.holder)))
        {
            return Err(FlockError::InvalidHolder);
        }
        if let Some(entry) = state.entries.get_mut(&key) {
            if entry.mode != mode {
                return Ok(None);
            }
            if let Some(token) = held {
                *entry
                    .holders
                    .get_mut(&token.holder)
                    .expect("validated holder") += 1;
                return Ok(Some(LockGuard {
                    registry: self.inner.clone(),
                    token: token.clone(),
                    mode,
                }));
            }
            if mode == LockMode::Exclusive {
                return Ok(None);
            }
        } else {
            let file = LockFile::open(key.path())?;
            if !file.try_lock(mode)? {
                return Ok(None);
            }
            state.entries.insert(
                key.clone(),
                Entry {
                    mode,
                    _file: file,
                    holders: HashMap::new(),
                },
            );
        }
        let holder = state.next;
        state.next = state
            .next
            .checked_add(1)
            .expect("holder identifiers exhausted");
        state
            .entries
            .get_mut(&key)
            .expect("entry exists")
            .holders
            .insert(holder, 1);
        let token = HeldToken {
            registry: Arc::downgrade(&self.inner),
            key,
            holder,
        };
        Ok(Some(LockGuard {
            registry: self.inner.clone(),
            token,
            mode,
        }))
    }
    /// Acquire a lock, polling external holders and observing cancellation.
    pub async fn acquire(
        &self,
        key: LockKey,
        mode: LockMode,
        held: Option<&HeldToken>,
        cancel: CancellationToken,
    ) -> Result<LockGuard, FlockError> {
        loop {
            let notified = self.inner.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if cancel.is_cancelled() {
                return Err(FlockError::Cancelled);
            }
            if let Some(guard) = self.try_acquire(key.clone(), mode, held)? {
                return Ok(guard);
            }
            tokio::select! { _ = cancel.cancelled() => return Err(FlockError::Cancelled), _ = &mut notified => {}, _ = tokio::time::sleep(Duration::from_millis(25)) => {} }
        }
    }
}
