use common::workspace;
use noko_formal_harness::registry::RegistrySnapshot;

mod common;

#[test]
fn snapshot_is_valid() {
    let snapshot =
        RegistrySnapshot::load(&workspace().join("testdata/formal/registry.json")).unwrap();
    assert!(snapshot.entries.len() > 700);
}

#[test]
fn live_registry_matches_snapshot() {
    let config = common::config();
    if !config.live {
        return;
    }
    let snapshot =
        RegistrySnapshot::load(&workspace().join("testdata/formal/registry.json")).unwrap();
    snapshot.compare_live(&config.oracle_bin).unwrap();
}

#[test]
fn rejects_duplicate_entries_and_unsorted_args() {
    let mut snapshot =
        RegistrySnapshot::load(&workspace().join("testdata/formal/registry.json")).unwrap();
    snapshot.entries.push(snapshot.entries[0].clone());
    assert!(snapshot.validate().is_err());
    snapshot.entries.pop();
    snapshot.entries[0].args = vec!["z".into(), "a".into()];
    assert!(snapshot.validate().is_err());
}
