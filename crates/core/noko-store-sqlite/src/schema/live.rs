//! In-process registry of admitted session databases.
//!
//! Turso holds process-scoped `fcntl` locks on a live database inode, and
//! closing *any* descriptor on that inode in this process releases them. Store
//! admission therefore never opens a descriptor on a main database that this
//! process already holds open through an admitted [`Database`]; such opens are
//! served through the live database instead. The admission mutex serializes
//! descriptor-based inspection against writable opens made through this crate.
//! Lock order: the per-root schema `flock` (when taken) before [`admission`].
#![forbid(unsafe_code)]
use noko_sqlitex::turso::Database;
use std::{
    any::Any,
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError, Weak},
};

type Handle = Weak<dyn Any + Send + Sync>;
/// Live handles keyed by the main database `(dev, ino)`.
type Registry = HashMap<(u64, u64), Vec<Handle>>;

static ADMISSION: Mutex<()> = Mutex::new(());
static LIVE: LazyLock<Mutex<Registry>> = LazyLock::new(|| Mutex::new(HashMap::new()));

/// Serialize descriptor-based inspection with writable admission in-process.
pub(crate) fn admission() -> MutexGuard<'static, ()> {
    ADMISSION.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Record an admitted database as live until its connection is dropped.
pub(crate) fn register(id: (u64, u64), db: &Database) {
    let strong: Arc<dyn Any + Send + Sync> = db.interrupt_handle();
    let mut live = LIVE.lock().unwrap_or_else(PoisonError::into_inner);
    live.retain(|_, handles| {
        handles.retain(|handle| handle.strong_count() > 0);
        !handles.is_empty()
    });
    live.entry(id).or_default().push(Arc::downgrade(&strong));
}

/// Whether an admitted database for this inode is still open in this process.
pub(crate) fn is_live(id: (u64, u64)) -> bool {
    LIVE.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(&id)
        .is_some_and(|handles| handles.iter().any(|handle| handle.strong_count() > 0))
}
