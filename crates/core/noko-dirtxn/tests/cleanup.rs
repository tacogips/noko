use noko_dirtxn::dirtxn::{CleanupError, PhysicalMarkerState, PinnedRecordCleanup};
use noko_fsafe::Root;
use std::fmt::Write;

fn marker(dir: &std::path::Path, bytes: &[u8]) -> PinnedRecordCleanup {
    let root = Root::open(&dir.canonicalize().unwrap(), true, None).unwrap();
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut hex = String::new();
    for byte in digest.as_ref() {
        write!(&mut hex, "{byte:02x}").unwrap();
    }
    root.write_atomic("active.json", bytes, 0o600).unwrap();
    root.write_atomic("active.json.sha256", format!("{hex}\n").as_bytes(), 0o600)
        .unwrap();
    PinnedRecordCleanup::new(root, "active.json").unwrap()
}
#[test]
fn interrupted_cleanup_requires_unique_authenticated_terminal() {
    let dir = tempfile::tempdir().unwrap();
    let bytes = br#"{"schemaVersion":1,"transactionId":"t"}"#.to_vec();
    let cleanup = marker(dir.path(), &bytes);
    assert_eq!(cleanup.read_canonical().unwrap(), bytes);
    assert!(
        cleanup
            .remove_authenticated_terminal(std::slice::from_ref(&bytes), || Err(
                CleanupError::NoActionAmbiguous
            ))
            .is_err()
    );
    assert!(matches!(
        cleanup.classify().unwrap(),
        PhysicalMarkerState::SidecarOnly(_)
    ));
    assert!(
        cleanup
            .remove_authenticated_terminal(&[b"{}".to_vec()], || Ok(()))
            .is_err()
    );
    assert!(
        cleanup
            .remove_authenticated_terminal(&[bytes.clone(), bytes.clone()], || Ok(()))
            .is_err()
    );
    assert!(dir.path().join("active.json.sha256").exists());
    cleanup
        .remove_authenticated_terminal(&[bytes], || Ok(()))
        .unwrap();
    assert_eq!(cleanup.classify().unwrap(), PhysicalMarkerState::Absent);
}
#[test]
fn record_only_and_nonregular_are_not_removed() {
    let dir = tempfile::tempdir().unwrap();
    let cleanup = marker(dir.path(), b"{}");
    std::fs::remove_file(dir.path().join("active.json.sha256")).unwrap();
    assert_eq!(cleanup.classify().unwrap(), PhysicalMarkerState::RecordOnly);
    assert!(
        cleanup
            .remove_authenticated_terminal(&[b"{}".to_vec()], || Ok(()))
            .is_err()
    );
    assert!(dir.path().join("active.json").exists());
    std::fs::create_dir(dir.path().join("active.json.sha256")).unwrap();
    assert_eq!(cleanup.classify().unwrap(), PhysicalMarkerState::NonRegular);
    assert!(
        cleanup
            .remove_authenticated_terminal(&[b"{}".to_vec()], || Ok(()))
            .is_err()
    );
}
