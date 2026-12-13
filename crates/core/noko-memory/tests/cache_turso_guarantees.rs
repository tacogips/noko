//! Turso cache guarantees: fail-closed canonical key admission (`D41-CACHE-NFC`)
//! and physical erasure of deleted or replaced payload bytes (`D41-CACHE-SCRUB`).
#![cfg(unix)]
mod support;

use noko_memory::cache::{CacheError, CachePut, CacheReference, CacheStore};
use serde_json::json;
use std::path::Path;

const NOW: i64 = 1_700_000_000_000;
const COMPOSED: &str = "caf\u{00e9}";
const DECOMPOSED: &str = "cafe\u{0301}";

fn private_tempdir() -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

fn put(key: &str, payload: serde_json::Value) -> CachePut {
    CachePut {
        key: key.into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload,
        protect_from_eviction: false,
    }
}

/// Main and WAL bytes, used to prove a rejected admission mutated nothing.
fn files(root: &Path, leaf: &str) -> (Vec<u8>, Vec<u8>) {
    (
        std::fs::read(root.join(leaf)).unwrap(),
        std::fs::read(root.join(format!("{leaf}-wal"))).unwrap_or_default(),
    )
}

fn contains(haystack: &[u8], needle: &str) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle.as_bytes())
}

fn assert_invalid(result: Result<impl std::fmt::Debug, CacheError>, reason: &str) {
    match result {
        Err(CacheError::Invalid(actual)) => assert_eq!(actual, reason),
        other => panic!("expected Invalid({reason}), got {other:?}"),
    }
}

#[test]
fn cache_nfc_admission_rejects_mismatched_stored_canonical_row() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("nfc", "alpha", &[put("item", json!(1))], NOW)
        .unwrap();
    let path = tmp.path().join("nfc.cache.sqlite");
    support::cache_fixture(
        &path,
        false,
        "UPDATE cache_entries SET scope_nfc='beta' WHERE scope='alpha' AND key='item'",
    );
    let before = files(tmp.path(), "nfc.cache.sqlite");
    assert_invalid(
        store.keys("nfc", "alpha", 10),
        "mismatched canonical cache keys",
    );
    assert_invalid(
        store.put("nfc", "alpha", &[put("other", json!(2))], NOW),
        "mismatched canonical cache keys",
    );
    assert_eq!(files(tmp.path(), "nfc.cache.sqlite"), before);
}

#[test]
fn cache_nfc_admission_rejects_composed_and_decomposed_duplicates() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("dup", "scope", &[put(COMPOSED, json!(1))], NOW)
        .unwrap();
    let path = tmp.path().join("dup.cache.sqlite");
    // The greenfield UNIQUE(scope_nfc,key_nfc) constraint forbids this state, so
    // rebuild the table without it to simulate a tampered or corrupted file.
    support::cache_fixture(
        &path,
        false,
        &format!(
            "CREATE TABLE loose(scope TEXT NOT NULL,key TEXT NOT NULL,scope_nfc TEXT NOT NULL,key_nfc TEXT NOT NULL,payload_json TEXT NOT NULL,fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,protected INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(scope,key));
             INSERT INTO loose SELECT * FROM cache_entries;
             INSERT INTO loose SELECT scope,'{DECOMPOSED}',scope_nfc,key_nfc,payload_json,fetched_ms,revision,byte_count,access_seq+1,protected FROM cache_entries;
             DROP TABLE cache_entries;
             ALTER TABLE loose RENAME TO cache_entries;"
        ),
    );
    let before = files(tmp.path(), "dup.cache.sqlite");
    assert_invalid(
        store.get("dup", "scope", &[COMPOSED.into()], NOW, 65536, false),
        "ambiguous canonical cache keys",
    );
    assert_eq!(files(tmp.path(), "dup.cache.sqlite"), before);
}

#[test]
fn cache_nfc_admission_treats_valid_spellings_identically() {
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("same", "scope", &[put(COMPOSED, json!("first"))], NOW)
        .unwrap();
    let read = store
        .get("same", "scope", &[DECOMPOSED.into()], NOW, 65536, false)
        .unwrap();
    assert_eq!(read.results[0].status, "hit");
    assert_eq!(
        read.results[0].entry.as_ref().unwrap().payload,
        Some(json!("first"))
    );
    // Overwriting through the other spelling replaces the same canonical row.
    let overwritten = store
        .put("same", "scope", &[put(DECOMPOSED, json!("second"))], NOW)
        .unwrap();
    assert_eq!(overwritten.stats.entry_count, 1);
    let revision = overwritten.results[0]
        .entry
        .as_ref()
        .unwrap()
        .revision
        .clone();
    let reread = store
        .get("same", "scope", &[COMPOSED.into()], NOW, 65536, false)
        .unwrap();
    assert_eq!(
        reread.results[0].entry.as_ref().unwrap().payload,
        Some(json!("second"))
    );
    assert_eq!(store.keys("same", "scope", 10).unwrap().len(), 1);
    let deleted = store
        .delete(
            "same",
            "scope",
            &[CacheReference {
                key: COMPOSED.into(),
                revision,
            }],
            NOW,
        )
        .unwrap();
    assert_eq!(deleted.deleted_count, 1);
    assert!(store.keys("same", "scope", 10).unwrap().is_empty());
}

#[test]
fn cache_scrub_erases_deleted_and_replaced_payload_bytes() {
    const DELETED: &str = "NOKO_DELETED_PAYLOAD_SENTINEL";
    const REPLACED: &str = "NOKO_REPLACED_PAYLOAD_SENTINEL";
    const LIVE: &str = "NOKO_LIVE_PAYLOAD_SENTINEL";
    let mut overflow = DELETED.to_owned();
    overflow.push_str(&"Z".repeat(12 * 1024));
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    let stored = store
        .put(
            "erase",
            "scope",
            &[
                put("deleted", json!(overflow)),
                put("live", json!(LIVE)),
                put("replaced", json!(REPLACED)),
            ],
            NOW,
        )
        .unwrap();
    let (main, _) = files(tmp.path(), "erase.cache.sqlite");
    assert!(contains(&main, DELETED) && contains(&main, REPLACED));
    let revision = stored.results[0].entry.as_ref().unwrap().revision.clone();
    store
        .delete(
            "erase",
            "scope",
            &[CacheReference {
                key: "deleted".into(),
                revision,
            }],
            NOW,
        )
        .unwrap();
    store
        .put("erase", "scope", &[put("replaced", json!("fresh"))], NOW)
        .unwrap();
    let (main, wal) = files(tmp.path(), "erase.cache.sqlite");
    assert!(wal.is_empty(), "every operation leaves an empty WAL");
    for gone in [DELETED, REPLACED] {
        assert!(!contains(&main, gone), "{gone} survived on disk");
    }
    assert!(contains(&main, LIVE));
    assert_eq!(
        support::cache_count(
            &tmp.path().join("erase.cache.sqlite"),
            "SELECT pending FROM cache_scrub_state WHERE id=1"
        ),
        0
    );
}

#[test]
fn cache_scrub_erases_expired_payload_bytes() {
    const EXPIRED: &str = "NOKO_EXPIRED_PAYLOAD_SENTINEL";
    let tmp = private_tempdir();
    let store = CacheStore::new(tmp.path());
    store
        .put("expire", "scope", &[put("old", json!(EXPIRED))], NOW)
        .unwrap();
    store.prune("expire", NOW + 2 * 86_400_000).unwrap();
    let (main, wal) = files(tmp.path(), "expire.cache.sqlite");
    assert!(wal.is_empty());
    assert!(!contains(&main, EXPIRED));
}
