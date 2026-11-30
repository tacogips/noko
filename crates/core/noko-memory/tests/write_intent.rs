use noko_memory::{
    kvstore::KvStore,
    write_intent::{IntentError, WriteIntentStore},
};
use serde_json::json;

#[test]
fn stage_reopen_alternate_release_and_owner() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("intents");
    let store = WriteIntentStore::new(root.clone(), "test".into(), "one".into());
    let first = store.stage("one", "{\"x\":1}", None).unwrap();
    assert_eq!(first.slot, 0);
    assert_eq!(
        serde_json::to_value(&first).unwrap()["ownerSHA256"],
        first.owner_sha256
    );
    let reopened = WriteIntentStore::new(root.clone(), "test".into(), "one".into());
    assert_eq!(reopened.load(&first).unwrap().as_deref(), Some("{\"x\":1}"));
    assert_eq!(
        reopened.stage("one", "{\"x\":1}", Some(&first)).unwrap(),
        first
    );
    let second = reopened.stage("two", "[2]", Some(&first)).unwrap();
    assert_eq!(second.slot, 1);
    let third = reopened.stage("three", "3", Some(&second)).unwrap();
    assert_eq!(third.slot, 0);
    assert_eq!(reopened.load(&first).unwrap(), None);
    assert!(matches!(
        reopened.stage("four", "4", Some(&first)),
        Err(IntentError::Changed)
    ));
    let other = WriteIntentStore::new(root, "test".into(), "two".into());
    assert!(matches!(other.load(&second), Err(IntentError::Invalid)));
    reopened.clear().unwrap();
    assert_eq!(reopened.load(&second).unwrap(), None);
}

#[test]
fn detects_tampered_payload_and_rejects_bad_inputs() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("intents");
    let store = WriteIntentStore::new(root.clone(), "test".into(), "scope".into());
    let reference = store.stage("key", "true", None).unwrap();
    let kv = KvStore::new(&root, "test").unwrap();
    let old = kv.get("scope", "write-intents-v1").unwrap().unwrap();
    let mut bad = old.clone();
    bad["slots"][0]["serializedJSON"] = json!("false");
    assert!(
        kv.compare_exchange("scope", "write-intents-v1", Some(&old), Some(&bad))
            .unwrap()
    );
    assert!(
        !kv.compare_exchange("scope", "write-intents-v1", Some(&old), Some(&old))
            .unwrap()
    );
    assert!(matches!(store.load(&reference), Err(IntentError::Changed)));
    assert!(matches!(
        store.stage("bad\nkey", "true", None),
        Err(IntentError::Invalid)
    ));
}
