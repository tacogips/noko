//! Process-local inode open gates and the live-database identity registry.
//!
//! Turso's `UnixFile::lock_file` and `noko_fsafe::shared_wal::file_lock` take
//! process-scoped POSIX `fcntl(F_SETLK)` locks, so closing *any* descriptor on an
//! inode this process holds open drops those locks for every descriptor. The
//! facade therefore upholds one invariant: it never opens and closes an OS file
//! descriptor on a database inode while that inode is open in this process
//! through a live `Arc<turso::core::Database>`.
//!
//! Two pieces enforce it:
//! - [`lock_inode`] serializes, per `(st_dev, st_ino)`, snapshot capture (which
//!   opens and closes descriptors) against writable open-and-record (which makes
//!   the inode live). The outer map mutex is held only for lookup, insert and
//!   pruning; the per-inode gate is held only for bounded work without busy waits.
//! - [`live_database`] / [`record_identity`] track every live writable
//!   `Database` opened through the facade so capture can serve reads through the
//!   live handle instead of opening descriptors.
use ::turso::core::io::FileId;
use std::collections::HashMap;
use std::fs::File;
use std::os::fd::IntoRawFd;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard, Weak};

use super::SqlitexError;

pub(crate) type CoreDatabase = ::turso::core::Database;
type LiveMap = HashMap<usize, (Weak<CoreDatabase>, FileId)>;

/// Live facade databases keyed by `Arc::as_ptr`, with the inode they hold open.
static OPEN_IDENTITY_LOCK: LazyLock<Mutex<LiveMap>> = LazyLock::new(|| Mutex::new(HashMap::new()));
/// Per-inode open gates; entries are pruned once no guard or waiter holds them.
static INODE_GATES: LazyLock<Mutex<HashMap<FileId, Weak<Gate>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[derive(Default)]
struct Gate {
    held: Mutex<bool>,
    released: Condvar,
}

/// Exclusive ownership of one inode's open gate; released on drop.
pub(crate) struct InodeGuard {
    id: FileId,
    gate: Arc<Gate>,
}

impl InodeGuard {
    /// The inode this guard serializes.
    pub(crate) fn id(&self) -> FileId {
        self.id
    }
}

impl Drop for InodeGuard {
    fn drop(&mut self) {
        *lock(&self.gate.held) = false;
        self.gate.released.notify_one();
    }
}

fn gate_for(id: FileId) -> Arc<Gate> {
    let mut gates = lock(&INODE_GATES);
    gates.retain(|_, gate| gate.strong_count() > 0);
    if let Some(gate) = gates.get(&id).and_then(Weak::upgrade) {
        return gate;
    }
    let gate = Arc::new(Gate::default());
    gates.insert(id, Arc::downgrade(&gate));
    gate
}

/// Blocks until this thread owns the open gate for `id`.
///
/// The gate is not re-entrant: a thread must not lock the same inode twice.
pub(crate) fn lock_inode(id: FileId) -> InodeGuard {
    let gate = gate_for(id);
    {
        let mut held = lock(&gate.held);
        while *held {
            held = gate
                .released
                .wait(held)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
        }
        *held = true;
    }
    InodeGuard { id, gate }
}

/// Takes the open gate for `id` only if it is free right now.
pub(crate) fn try_lock_inode(id: FileId) -> Option<InodeGuard> {
    let gate = gate_for(id);
    {
        let mut held = lock(&gate.held);
        if *held {
            return None;
        }
        *held = true;
    }
    Some(InodeGuard { id, gate })
}

/// Path-only `lstat(2)` identity (zero descriptors opened or closed).
///
/// Returns `Ok(None)` when the path does not exist and rejects final-component
/// symlinks, matching the kernel `O_NOFOLLOW` opens used for every database file.
pub(crate) fn path_identity(path: &Path) -> Result<Option<FileId>, SqlitexError> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => {
            Err(SqlitexError::SymlinkRejected(path.to_path_buf()))
        }
        Ok(meta) => Ok(Some(FileId {
            dev: meta.dev(),
            ino: meta.ino(),
        })),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn key(db: &Arc<CoreDatabase>) -> usize {
    Arc::as_ptr(db) as usize
}

fn prune(map: &mut LiveMap) {
    map.retain(|_, (weak, _)| weak.strong_count() > 0);
}

/// Returns a live facade database that holds inode `id` open, if any.
pub(crate) fn live_database(id: FileId) -> Option<Arc<CoreDatabase>> {
    let mut map = lock(&OPEN_IDENTITY_LOCK);
    prune(&mut map);
    map.values()
        .filter(|(_, recorded)| *recorded == id)
        .find_map(|(weak, _)| weak.upgrade())
}

/// Returns the inode recorded for exactly this database instance.
pub(crate) fn tracked_identity(db: &Arc<CoreDatabase>) -> Option<FileId> {
    let mut map = lock(&OPEN_IDENTITY_LOCK);
    prune(&mut map);
    map.get(&key(db))
        .filter(|(weak, _)| {
            weak.upgrade()
                .is_some_and(|existing| Arc::ptr_eq(&existing, db))
        })
        .map(|(_, id)| *id)
}

/// Records `db` as holding inode `id`; fails when it is already recorded with a
/// different inode.
pub(crate) fn record_identity(db: &Arc<CoreDatabase>, id: FileId) -> Result<(), FileId> {
    let mut map = lock(&OPEN_IDENTITY_LOCK);
    prune(&mut map);
    if let Some((weak, recorded)) = map.get(&key(db))
        && weak
            .upgrade()
            .is_some_and(|existing| Arc::ptr_eq(&existing, db))
    {
        return if *recorded == id {
            Ok(())
        } else {
            Err(*recorded)
        };
    }
    map.insert(key(db), (Arc::downgrade(db), id));
    Ok(())
}

/// Releases a descriptor that turned out to reference an unexpected inode.
///
/// Closing it is only safe when no live in-process database holds that inode
/// and no concurrent open of it is in progress. Otherwise the descriptor is
/// intentionally leaked: a bounded leak under a concurrent path-replacement race
/// is preferable to silently dropping another database's cross-process lock.
pub(crate) fn dispose_unexpected_fd(file: File) {
    let Ok(meta) = file.metadata() else {
        let _leaked = file.into_raw_fd();
        return;
    };
    let id = FileId {
        dev: meta.dev(),
        ino: meta.ino(),
    };
    let Some(guard) = try_lock_inode(id) else {
        let _leaked = file.into_raw_fd();
        return;
    };
    if live_database(id).is_some() {
        let _leaked = file.into_raw_fd();
    } else {
        drop(file);
    }
    drop(guard);
}

#[cfg(test)]
mod tests {
    use super::{lock_inode, try_lock_inode};
    use ::turso::core::io::FileId;
    use std::sync::{Arc, Barrier};

    #[test]
    fn inode_gate_is_exclusive_per_inode_and_released_on_drop() {
        let a = FileId {
            dev: u64::MAX - 7,
            ino: 1,
        };
        let b = FileId {
            dev: u64::MAX - 7,
            ino: 2,
        };
        let guard = lock_inode(a);
        assert!(try_lock_inode(a).is_none());
        let other = try_lock_inode(b).expect("distinct inodes do not contend");
        drop(other);
        let barrier = Arc::new(Barrier::new(2));
        let waiter = {
            let barrier = Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                lock_inode(a).id()
            })
        };
        barrier.wait();
        std::thread::sleep(std::time::Duration::from_millis(20));
        assert!(!waiter.is_finished());
        drop(guard);
        assert_eq!(waiter.join().unwrap(), a);
        assert!(try_lock_inode(a).is_some());
    }
}
