use std::{collections::BTreeMap, fs};

use noko_registry::bundle::loader::{AuthoredOverlay, BundleReader, LoadError};

#[test]
fn authored_overlay_is_exclusive_and_bounded() {
    let overlay = AuthoredOverlay::new(BTreeMap::from([
        ("workflow.json".into(), br#"{"id":"child"}"#.to_vec()),
        ("nodes/prompt.txt".into(), b"hello".to_vec()),
    ]))
    .unwrap();
    let reader = BundleReader::Overlay(overlay);
    assert_eq!(reader.workflow(100).unwrap().id.as_str(), "child");
    assert_eq!(reader.read("nodes/prompt.txt", 5).unwrap(), b"hello");
    assert!(matches!(
        reader.read("nodes/prompt.txt", 4),
        Err(LoadError::TooLarge)
    ));
    assert!(matches!(
        reader.read("missing.txt", 100),
        Err(LoadError::MissingOverlayFile)
    ));
    assert!(matches!(
        reader.read("../outside", 100),
        Err(LoadError::InvalidPath)
    ));
    assert!(AuthoredOverlay::new(BTreeMap::from([("../outside".into(), vec![])])).is_err());
}

#[cfg(unix)]
#[test]
fn bundle_disk_reader_rejects_symlinks_and_escapes() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap();
    fs::write(dir.join("workflow.json"), br#"{"id":"disk"}"#).unwrap();
    symlink("workflow.json", dir.join("link")).unwrap();
    let reader = BundleReader::open(&dir).unwrap();
    assert_eq!(reader.workflow(100).unwrap().id.as_str(), "disk");
    assert!(reader.read("link", 100).is_err());
    assert!(reader.read("../workflow.json", 100).is_err());
}
