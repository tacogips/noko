use noko_memory::cache::{CacheError, CachePut, CacheReference, CacheStore};
use serde_json::json;
use std::sync::{Arc, Barrier};

const NOW: i64 = 1_700_000_000_000;

fn entry() -> CachePut {
    CachePut {
        key: "key".into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload: json!({"value": 1}),
        protect_from_eviction: false,
    }
}

fn exchange(store: &CacheStore, expected: Option<&str>) -> String {
    store
        .exchange("cache", "scope", &entry(), expected, NOW, 1024)
        .unwrap()["revision"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
fn exchange_revision_survives_identical_replacement_deletion_expiry_and_reopen() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = CacheStore::new(dir.path());
    let first = exchange(&store, None);
    let second = exchange(&store, Some(&first));
    assert_ne!(first, second);
    assert!(matches!(
        store.exchange("cache", "scope", &entry(), Some(&first), NOW, 1024),
        Err(CacheError::RevisionConflict(_))
    ));
    store.put("cache", "scope", &[entry()], NOW).unwrap();
    assert!(matches!(
        store.exchange("cache", "scope", &entry(), Some(&second), NOW, 1024),
        Err(CacheError::RevisionConflict(_))
    ));
    let ordinary = store
        .get("cache", "scope", &["key".into()], NOW, 1024 * 8, false)
        .unwrap()
        .results[0]
        .entry
        .as_ref()
        .unwrap()
        .revision
        .clone();
    store
        .delete(
            "cache",
            "scope",
            &[CacheReference {
                key: "key".into(),
                revision: ordinary,
            }],
            NOW,
        )
        .unwrap();
    let third = exchange(&store, None);
    assert_ne!(third, first);
    store.prune("cache", NOW + 86_400_000).unwrap();
    let reopened = CacheStore::new(dir.path());
    let fourth = exchange(&reopened, None);
    assert_ne!(third, fourth);
    for stale in [&first, &second, &third] {
        assert!(matches!(
            reopened.exchange("cache", "scope", &entry(), Some(stale), NOW, 1024),
            Err(CacheError::RevisionConflict(_))
        ));
    }
    assert_eq!(
        reopened
            .get("cache", "scope", &["key".into()], NOW, 8192, false)
            .unwrap()
            .results[0]
            .entry
            .as_ref()
            .unwrap()
            .revision,
        fourth
    );
}

#[test]
fn concurrent_handles_allow_one_exchange_and_persist_winner() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let first = CacheStore::new(dir.path());
    let initial = exchange(&first, None);
    let barrier = Arc::new(Barrier::new(2));
    let results = std::thread::scope(|s| {
        let handles: Vec<_> = (0..2)
            .map(|_| {
                let store = CacheStore::new(dir.path());
                let barrier = barrier.clone();
                let initial = initial.clone();
                s.spawn(move || {
                    barrier.wait();
                    for _ in 0..500 {
                        match store.exchange("cache", "scope", &entry(), Some(&initial), NOW, 1024)
                        {
                            Err(CacheError::Busy) => {
                                std::thread::sleep(std::time::Duration::from_millis(2))
                            }
                            result => return result,
                        }
                    }
                    panic!("cache remained busy")
                })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
    assert_eq!(
        results
            .iter()
            .filter(|r| matches!(r, Err(CacheError::RevisionConflict(_))))
            .count(),
        1
    );
    let winner = results.iter().find_map(|r| r.as_ref().ok()).unwrap()["revision"]
        .as_str()
        .unwrap();
    let reopened = CacheStore::new(dir.path());
    assert_eq!(
        reopened
            .get("cache", "scope", &["key".into()], NOW, 8192, false)
            .unwrap()
            .results[0]
            .entry
            .as_ref()
            .unwrap()
            .revision,
        winner
    );
    assert!(matches!(
        reopened.exchange("cache", "scope", &entry(), Some(&initial), NOW, 1024),
        Err(CacheError::RevisionConflict(_))
    ));
}
