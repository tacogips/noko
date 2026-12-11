use noko_store_sqlite::{SqliteStore, inbound_receipts::claim_inbound_receipt_in, schema};

fn store(dir: &tempfile::TempDir) -> SqliteStore {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap())
}

#[test]
fn list_inbound_receipts_orders_and_limits() {
    let dir = tempfile::tempdir().unwrap();
    let store = store(&dir);
    for receipt in ["one", "two", "three"] {
        store
            .immediate_transaction(|tx| {
                claim_inbound_receipt_in(tx, "origin", "workflow", receipt, "session")
            })
            .unwrap();
    }
    let rows = store.list_inbound_receipts(2).unwrap();
    assert_eq!(
        rows.iter().map(|r| r.receipt.as_str()).collect::<Vec<_>>(),
        ["three", "two"]
    );
    assert!(store.list_inbound_receipts(0).is_err());
    assert!(store.list_inbound_receipts(1001).is_err());
    assert_eq!(rows[0].state, "claimed");
    store
        .mark_inbound_receipt_dispatch_started("origin", "workflow", "three", "session")
        .unwrap();
    assert_eq!(
        store.list_inbound_receipts(1).unwrap()[0].state,
        "dispatch_started"
    );
    store
        .mark_inbound_receipt_delivered("origin", "workflow", "three", "session")
        .unwrap();
    assert_eq!(
        store.list_inbound_receipts(1).unwrap()[0].state,
        "delivered"
    );
}

#[test]
fn list_inbound_receipts_has_no_payload_fields() {
    let dir = tempfile::tempdir().unwrap();
    let store = store(&dir);
    store
        .immediate_transaction(|tx| {
            claim_inbound_receipt_in(tx, "secret-origin", "secret-workflow", "receipt", "session")
        })
        .unwrap();
    let summary = format!("{:?}", store.list_inbound_receipts(10).unwrap());
    assert!(!summary.contains("secret-origin"));
    assert!(!summary.contains("secret-workflow"));
}
