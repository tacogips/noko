use noko_audit::matrix::{Gate, Matrix, Signoff, gate_satisfied, unsatisfied, validate_signoff};
use std::fs;

fn gate() -> Gate {
    Gate {
        id: "g".into(),
        command: "test command".into(),
        evidence: vec!["gate.log".into()],
        required: true,
        waiver_ref: None,
    }
}
#[test]
fn evidence_must_match_command_revision_and_complete_success() {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("gate.log");
    let gate = gate();
    assert!(!gate_satisfied(&gate, dir.path(), "abc", ""));
    for log in [
        "wrong\nREVISION=abc\nEXIT_STATUS=0\n",
        "test command\nREVISION=abc\nEXIT_STATUS=1\n",
        "test command\nREVISION=abc\nEXIT_STATUS=0",
        "test command\n",
        "test command\nREVISION=abc\n",
        "test command\nREVISION=old\nEXIT_STATUS=0\n",
    ] {
        fs::write(&path, log).expect("write");
        assert!(!gate_satisfied(&gate, dir.path(), "abc", ""), "{log:?}");
    }
    fs::write(&path, "test command\nREVISION=abc\nEXIT_STATUS=0\n").expect("write");
    assert!(gate_satisfied(&gate, dir.path(), "abc", ""));
    fs::write(&path, "test command \t\nREVISION=abc\nEXIT_STATUS=0\n").expect("write");
    assert!(gate_satisfied(&gate, dir.path(), "abc", ""));
}
#[test]
fn unknown_waiver_fails() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut gate = gate();
    gate.waiver_ref = Some("D-TEST".into());
    assert!(!gate_satisfied(&gate, dir.path(), "abc", "D-TEST-OTHER"));
    assert!(gate_satisfied(
        &gate,
        dir.path(),
        "abc",
        "Decision D-TEST: approved"
    ));
}
#[test]
fn signoff_and_matrix_validation() {
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir().expect("tempdir");
    let bytes = b"synthetic matrix";
    let matrix = Matrix {
        area: vec![noko_audit::matrix::Area {
            name: "test".into(),
            gate: vec![gate()],
        }],
    };
    let missing = unsatisfied(&matrix, dir.path(), "abc", "");
    let signoff = Signoff {
        owner: "owner".into(),
        date: "2026-12-06".into(),
        revision: "abc".into(),
        matrix_sha256: Sha256::digest(bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
        waivers: vec![],
    };
    assert!(!missing.is_empty());
    assert!(validate_signoff(&signoff, bytes, &matrix, &missing, "abc", "").is_err());
    fs::write(
        dir.path().join("gate.log"),
        "test command\nREVISION=abc\nEXIT_STATUS=0\n",
    )
    .expect("write");
    let missing = unsatisfied(&matrix, dir.path(), "abc", "");
    assert!(missing.is_empty());
    assert_eq!(
        validate_signoff(&signoff, bytes, &matrix, &missing, "abc", ""),
        Ok(true)
    );
    let mut wrong_hash = Signoff {
        matrix_sha256: "0".repeat(64),
        ..signoff
    };
    assert!(validate_signoff(&wrong_hash, bytes, &matrix, &missing, "abc", "").is_err());
    wrong_hash.matrix_sha256 = Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    wrong_hash.owner.clear();
    assert!(validate_signoff(&wrong_hash, bytes, &matrix, &missing, "abc", "").is_err());
    wrong_hash.owner = "owner".into();
    let mut stale_signoff = wrong_hash;
    stale_signoff.revision = "old".into();
    assert!(validate_signoff(&stale_signoff, bytes, &matrix, &missing, "abc", "").is_err());
}

#[test]
fn structural_errors_and_waiver_mismatch_fail() {
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir().expect("tempdir");
    assert!(!unsatisfied(&Matrix { area: vec![] }, dir.path(), "abc", "").is_empty());
    let mut waived = gate();
    waived.waiver_ref = Some("D-TEST".into());
    let matrix = Matrix {
        area: vec![noko_audit::matrix::Area {
            name: "test".into(),
            gate: vec![waived],
        }],
    };
    let bytes = b"test matrix";
    let digest = Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let mut signoff = Signoff {
        owner: "owner".into(),
        date: "2026-12-06".into(),
        revision: "abc".into(),
        matrix_sha256: digest,
        waivers: vec![],
    };
    let missing = unsatisfied(&matrix, dir.path(), "abc", "D-TEST");
    assert!(missing.is_empty());
    assert!(validate_signoff(&signoff, bytes, &matrix, &missing, "abc", "D-TEST").is_err());
    signoff.waivers.push("D-TEST".into());
    assert_eq!(
        validate_signoff(&signoff, bytes, &matrix, &missing, "abc", "D-TEST"),
        Ok(true)
    );
    let duplicate = Matrix {
        area: vec![noko_audit::matrix::Area {
            name: "test".into(),
            gate: vec![gate(), gate()],
        }],
    };
    assert!(
        unsatisfied(&duplicate, dir.path(), "abc", "")
            .iter()
            .any(|id| id == "invalid-matrix")
    );
}
