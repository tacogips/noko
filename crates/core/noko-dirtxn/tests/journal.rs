use noko_dirtxn::dirtxn::{GenerationJournalStore, JournalError};
use noko_fsafe::Root;
use serde_json::json;

fn store(dir: &std::path::Path) -> GenerationJournalStore {
    GenerationJournalStore::new(Root::open(&dir.canonicalize().unwrap(), true, None).unwrap())
}
#[test]
fn generations_are_immutable_contiguous_and_absorbing() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(dir.path());
    let preparing = json!({"id":"t", "phase":"preparing", "verification":null, "diagnostics":[]});
    let prepared =
        json!({"id":"t", "phase":"prepared", "verification":"ok", "diagnostics":["note"]});
    let failed = json!({"id":"t", "phase":"failed", "verification":"ok", "diagnostics":["note"]});
    journal.append(&preparing, || Ok(())).unwrap();
    assert!(
        journal
            .append(
                &json!({"id":"foreign", "phase":"prepared", "verification":"ok", "diagnostics":[]}),
                || Ok(())
            )
            .is_err()
    );
    journal.append(&prepared, || Ok(())).unwrap();
    journal.append(&failed, || Ok(())).unwrap();
    assert!(journal.append(&failed, || Ok(())).is_err());
    assert_eq!(journal.read().unwrap(), vec![preparing, prepared, failed]);
}
#[test]
fn partial_and_corrupt_entries_fail_closed() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(dir.path());
    let preparing = json!({"phase":"preparing", "verification":null, "diagnostics":[]});
    assert!(
        journal
            .append(&preparing, || Err(JournalError::Invalid))
            .is_err()
    );
    assert_eq!(journal.read().unwrap().len(), 0);
    journal.append(&preparing, || Ok(())).unwrap();
    let generation = dir.path().join("00000001-preparing");
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&generation, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::write(generation.join("extra"), b"x").unwrap();
    assert!(journal.read().is_err());
}
#[test]
fn read_ignores_staging_directories_without_deleting_them() {
    let dir = tempfile::tempdir().unwrap();
    let journal = store(dir.path());
    let preparing = json!({"phase":"preparing", "verification":null, "diagnostics":[]});
    journal.append(&preparing, || Ok(())).unwrap();
    let staging = dir.path().join(".tmp-in-flight");
    std::fs::create_dir(&staging).unwrap();
    std::fs::write(staging.join("record.json"), b"partial").unwrap();
    assert_eq!(journal.read().unwrap(), vec![preparing]);
    assert_eq!(
        std::fs::read(staging.join("record.json")).unwrap(),
        b"partial"
    );
}
