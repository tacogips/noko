use std::sync::{Arc, Barrier};

use noko_bot::{
    ids::{BotId, RequestId},
    requests::{RequestError, RequestKind, RequestStatus, SqliteRequestStore},
};

fn bot_id() -> BotId {
    uuid::Uuid::now_v7().try_into().unwrap()
}
fn request_id() -> RequestId {
    uuid::Uuid::now_v7().try_into().unwrap()
}
fn kind() -> RequestKind {
    RequestKind::Permission {
        action_summary: "perform action".into(),
        options: vec!["allow".into(), "deny".into()],
    }
}
fn store(path: &std::path::Path) -> SqliteRequestStore {
    SqliteRequestStore::new(noko_bot::schema::open(path, &noko_clock::SystemClock).unwrap())
}

#[test]
fn request_resolves_once() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("requests.sqlite"),
    );
    let id = request_id();
    store.open(id, bot_id(), kind(), 100).unwrap();
    store.resolve(id, "allow", "first", 99).unwrap();
    assert!(matches!(
        store.resolve(id, "deny", "second", 99),
        Err(RequestError::NotPending)
    ));
    assert_eq!(
        store.get(id).unwrap().unwrap().status,
        RequestStatus::Resolved {
            option_id: "allow".into(),
            correlation_id: "first".into()
        }
    );
}

#[test]
fn request_unknown_option_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("requests.sqlite"),
    );
    let id = request_id();
    let original = store.open(id, bot_id(), kind(), 100).unwrap();
    assert!(matches!(
        store.resolve(id, "unknown", "attempt", 1),
        Err(RequestError::UnknownOption)
    ));
    assert_eq!(store.get(id).unwrap().unwrap(), original);
}

#[test]
fn expired_request_not_resolvable() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = store(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("requests.sqlite"),
    );
    let id = request_id();
    store.open(id, bot_id(), kind(), 100).unwrap();
    assert!(matches!(
        store.resolve(id, "allow", "attempt", 100),
        Err(RequestError::Expired)
    ));
    assert_eq!(store.expire_due(100).unwrap(), 1);
    assert_eq!(
        store.get(id).unwrap().unwrap().status,
        RequestStatus::Expired
    );
    assert!(matches!(
        store.resolve(id, "allow", "attempt", 101),
        Err(RequestError::NotPending)
    ));
}

#[test]
fn concurrent_resolve_single_winner() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("requests.sqlite");
    let id = request_id();
    store(&path).open(id, bot_id(), kind(), 100).unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let handles: Vec<_> = ["first", "second"]
        .into_iter()
        .map(|correlation| {
            let mut connection = store(&path);
            let barrier = Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                connection.resolve(id, "allow", correlation, 1)
            })
        })
        .collect();
    let results: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
    assert_eq!(
        results
            .iter()
            .filter(|result| matches!(result, Err(RequestError::NotPending)))
            .count(),
        1
    );
}
