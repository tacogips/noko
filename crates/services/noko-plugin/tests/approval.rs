use chrono::Utc;
use noko_plugin::approval::{ApprovalKind, ApprovalReceipt, ReleaseId};

#[test]
fn approval_requires_verified_release_and_matching_tree() {
    let release = ReleaseId {
        registry: "official".into(),
        plugin: "fixture".into(),
        version: "1.0.0".into(),
        target: "linux-x64".into(),
        artifact_sha256: "a".repeat(64),
    };
    let receipt = ApprovalReceipt {
        release_id: release.clone(),
        installed_dir_digest: "b".repeat(64),
        approved_at: Utc::now(),
        kind: ApprovalKind::Unsandboxed,
        egress_hosts: Vec::new(),
    };
    assert!(!receipt.matches_installation(None, &"b".repeat(64), &ApprovalKind::Unsandboxed));
    assert!(receipt.matches_installation(
        Some(&release),
        &"b".repeat(64),
        &ApprovalKind::Unsandboxed
    ));
    assert!(!receipt.matches_installation(
        Some(&release),
        &"c".repeat(64),
        &ApprovalKind::Unsandboxed
    ));
    let mut updated = release;
    updated.artifact_sha256 = "c".repeat(64);
    assert!(!receipt.matches_installation(
        Some(&updated),
        &"b".repeat(64),
        &ApprovalKind::Unsandboxed
    ));
    assert!(!receipt.matches_installation(Some(&updated), &"b".repeat(64), &ApprovalKind::Egress));
}

#[test]
fn approval_receipt_round_trip_and_digest_drift() {
    use noko_plugin::approval::{installed_dir_digest, read_receipts, write_receipt};
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let tree = base.join("tree");
    std::fs::create_dir(&tree).unwrap();
    std::fs::write(tree.join("plugin"), b"original").unwrap();
    let digest = installed_dir_digest(&tree).unwrap();
    let release = ReleaseId {
        registry: "custom".into(),
        plugin: "fixture".into(),
        version: "1.0.0".into(),
        target: "any".into(),
        artifact_sha256: "a".repeat(64),
    };
    let receipt = ApprovalReceipt {
        release_id: release.clone(),
        installed_dir_digest: digest.clone(),
        approved_at: Utc::now(),
        kind: ApprovalKind::Unsandboxed,
        egress_hosts: vec![],
    };
    let config = base.join("config.toml");
    let text_id = format!("fixture@1.0.0+sha256:{}", "a".repeat(64));
    write_receipt(
        &config,
        &ApprovalKind::Unsandboxed,
        &text_id,
        Some(receipt.clone()),
    )
    .unwrap();
    let read = read_receipts(&config, &ApprovalKind::Unsandboxed).unwrap();
    assert_eq!(read, vec![receipt.clone()]);
    assert!(receipt.matches_installation(Some(&release), &digest, &ApprovalKind::Unsandboxed));
    std::fs::write(tree.join("plugin"), b"changed").unwrap();
    let changed = installed_dir_digest(&tree).unwrap();
    assert!(!receipt.matches_installation(Some(&release), &changed, &ApprovalKind::Unsandboxed));
    write_receipt(&config, &ApprovalKind::Unsandboxed, &text_id, None).unwrap();
    assert!(
        read_receipts(&config, &ApprovalKind::Unsandboxed)
            .unwrap()
            .is_empty()
    );
}
