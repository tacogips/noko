use crate::{FlockError, LockFile, LockMode};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

/// Device and inode of a lock file: the identity the OS lock is attached to.
pub(crate) type FileId = (u64, u64);

/// Attempts made by one non-blocking acquisition while the lock file keeps being replaced.
const REPLACEMENT_ATTEMPTS: usize = 8;

/// The path naming a registry lock. Paths resolving to the same file share one lock.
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
    // Keeping the file open also prevents the inode number from being reused.
    _file: LockFile,
    holders: HashMap<u64, usize>,
}
#[derive(Debug, Default)]
struct State {
    entries: HashMap<FileId, Entry>,
    next: u64,
}
impl State {
    fn add_holder(&mut self, id: FileId) -> Option<u64> {
        let holder = self.next;
        let entry = self.entries.get_mut(&id)?;
        self.next = self
            .next
            .checked_add(1)
            .expect("holder identifiers exhausted");
        entry.holders.insert(holder, 1);
        Some(holder)
    }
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
    id: FileId,
    holder: u64,
}
/// An acquired lock; releasing the last guard releases its OS lock.
#[derive(Debug)]
pub struct LockGuard {
    registry: Arc<Inner>,
    token: HeldToken,
    key: LockKey,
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
    /// Return the key this guard was acquired through.
    pub fn key(&self) -> &LockKey {
        &self.key
    }
}
impl Drop for LockGuard {
    fn drop(&mut self) {
        let mut state = self
            .registry
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = state.entries.get_mut(&self.token.id) {
            if let Some(depth) = entry.holders.get_mut(&self.token.holder) {
                *depth -= 1;
                if *depth == 0 {
                    entry.holders.remove(&self.token.holder);
                }
            }
            if entry.holders.is_empty() {
                state.entries.remove(&self.token.id);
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
    fn guard(&self, id: FileId, holder: u64, key: LockKey, mode: LockMode) -> LockGuard {
        LockGuard {
            registry: self.inner.clone(),
            token: HeldToken {
                registry: Arc::downgrade(&self.inner),
                id,
                holder,
            },
            key,
            mode,
        }
    }
    /// Attempt to acquire a registry lock without blocking on the OS lock.
    ///
    /// Locks are identified by the device and inode of the lock file, so aliases of one
    /// path (for example through a symlinked parent) are the same lock.
    ///
    /// # Errors
    /// [`FlockError::InvalidHolder`] if `held` is not an active holder in this registry of
    /// the file `key` currently names, and [`FlockError::ModeConflict`] if it holds that
    /// file in a mode other than `mode`.
    pub fn try_acquire(
        &self,
        key: LockKey,
        mode: LockMode,
        held: Option<&HeldToken>,
    ) -> Result<Option<LockGuard>, FlockError> {
        self.try_acquire_observed(key, mode, held, || {})
    }
    /// `after_lock` runs between taking an OS lock and verifying the path still names it.
    fn try_acquire_observed(
        &self,
        key: LockKey,
        mode: LockMode,
        held: Option<&HeldToken>,
        mut after_lock: impl FnMut(),
    ) -> Result<Option<LockGuard>, FlockError> {
        let mut state = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(token) = held {
            return self.reenter(&mut state, key, mode, token).map(Some);
        }
        for _ in 0..REPLACEMENT_ATTEMPTS {
            if let Some(id) = LockFile::path_identity(key.path())?
                && let Some(entry) = state.entries.get(&id)
            {
                if entry.mode != mode || mode == LockMode::Exclusive {
                    return Ok(None);
                }
                return Ok(state
                    .add_holder(id)
                    .map(|holder| self.guard(id, holder, key, mode)));
            }
            // Closing this descriptor cannot release a lock held through another one:
            // `flock` ownership belongs to the open file description.
            let file = LockFile::open(key.path())?;
            let id = file.identity()?;
            if state.entries.contains_key(&id) {
                continue;
            }
            if !file.try_lock(mode)? {
                return Ok(None);
            }
            after_lock();
            if LockFile::path_identity(key.path())? != Some(id) {
                // The file was unlinked or replaced before we locked it; drop and retry.
                continue;
            }
            state.entries.insert(
                id,
                Entry {
                    mode,
                    _file: file,
                    holders: HashMap::new(),
                },
            );
            return Ok(state
                .add_holder(id)
                .map(|holder| self.guard(id, holder, key, mode)));
        }
        Ok(None)
    }
    fn reenter(
        &self,
        state: &mut State,
        key: LockKey,
        mode: LockMode,
        token: &HeldToken,
    ) -> Result<LockGuard, FlockError> {
        if !token.registry.ptr_eq(&Arc::downgrade(&self.inner)) {
            return Err(FlockError::InvalidHolder);
        }
        let entry = state
            .entries
            .get_mut(&token.id)
            .ok_or(FlockError::InvalidHolder)?;
        let depth = entry
            .holders
            .get_mut(&token.holder)
            .ok_or(FlockError::InvalidHolder)?;
        if LockFile::path_identity(key.path())? != Some(token.id) {
            return Err(FlockError::InvalidHolder);
        }
        if entry.mode != mode {
            return Err(FlockError::ModeConflict);
        }
        *depth += 1;
        Ok(self.guard(token.id, token.holder, key, mode))
    }
    /// Acquire a lock, polling external holders and observing cancellation.
    ///
    /// # Errors
    /// [`FlockError::Cancelled`] once `cancel` fires, and the errors of
    /// [`Self::try_acquire`]; an invalid or mode-conflicting holder fails without waiting.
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

#[cfg(all(test, unix))]
mod tests;
