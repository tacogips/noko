use noko_gitexec::{FinalizationStore, StoreError};
use std::time::{Duration, Instant};

#[test]
fn busy_store_lock_stops_at_host_deadline() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repository = root.join("repository");
    std::fs::create_dir(&repository).unwrap();
    let store = FinalizationStore::open(&root.join("store"), &repository, &[]).unwrap();
    let held = store.lock().unwrap();
    let deadline = Instant::now() + Duration::from_millis(40);
    let result = store.lock_cancellable(|| Instant::now() >= deadline);
    assert!(matches!(result, Err(StoreError::Lock(_))));
    drop(held);
    assert!(store.lock_cancellable(|| false).is_ok());
}
