use noko_pkg::{
    install_plan::{
        Candidate, Change, PlanError, plan_ci, plan_remove, plan_upsert, replay_requests,
    },
    integrity,
    lockfile::{LockFile, LockSource},
    manifest::PackageKind,
};
use std::fs;

fn inspect(name: &str, deps: &[&str]) -> (tempfile::TempDir, integrity::PackageInspection) {
    let temp = tempfile::tempdir().unwrap();
    let deps = deps
        .iter()
        .map(|d| format!("\"{d}\""))
        .collect::<Vec<_>>()
        .join(",");
    let manifest = |digest: &str| {
        format!(
            r#"{{"name":"{name}","version":"1.0.0","kind":"workflow","dependencies":[{deps}],"integrity":{{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"{digest}"}}}}"#
        )
    };
    fs::write(
        temp.path().join("noko-package.json"),
        manifest(&format!("sha256:{}", "0".repeat(64))),
    )
    .unwrap();
    fs::write(
        temp.path().join("workflow.json"),
        r#"{"id":"example","nodes":[]}"#,
    )
    .unwrap();
    let path = temp.path().canonicalize().unwrap();
    let initial = integrity::inspect_package(&path).unwrap();
    fs::write(path.join("noko-package.json"), manifest(initial.digest())).unwrap();
    let inspection = integrity::inspect_package(&path).unwrap();
    (temp, inspection)
}
fn source() -> LockSource {
    LockSource {
        kind: "Source".into(),
        reference: None,
        git_revision: None,
        archive_digest_algorithm: None,
        archive_digest: None,
    }
}
fn candidate(inspection: &integrity::PackageInspection) -> Candidate<'_> {
    Candidate {
        registry: None,
        inspection,
        source: source(),
        branch: None,
        expected_digest: inspection.digest(),
    }
}

#[test]
fn order_missing_cycle_and_safe_removal() {
    let (_a_dir, a) = inspect("a", &["b"]);
    let (_b_dir, b) = inspect("b", &[]);
    assert!(matches!(
        plan_upsert(&LockFile::default(), &[candidate(&a)]),
        Err(PlanError::Missing { .. })
    ));
    let plan = plan_upsert(&LockFile::default(), &[candidate(&a), candidate(&b)]).unwrap();
    assert_eq!(plan.order, ["b", "a"]);
    assert_eq!(
        plan.changes,
        [Change::Upsert("b".into()), Change::Upsert("a".into())]
    );
    assert_eq!(plan.dependencies["a"], ["b"]);
    assert!(matches!(
        plan_remove(&plan.lock, "b"),
        Err(PlanError::Required { .. })
    ));
    assert!(plan_remove(&plan.lock, "a").is_ok());
    let (_cycle_dir, cycle) = inspect("b", &["a"]);
    assert!(
        matches!(plan_upsert(&plan.lock, &[candidate(&cycle)]), Err(PlanError::Cycle(path)) if path == ["a", "b", "a"])
    );
    assert!(matches!(
        plan_upsert(&LockFile::default(), &[candidate(&a), candidate(&a)]),
        Err(PlanError::Conflict(_))
    ));
}
#[test]
fn locked_replay_retains_bytes_and_rejects_mismatch() {
    let (_dir, a) = inspect("a", &[]);
    let plan = plan_upsert(&LockFile::default(), &[candidate(&a)]).unwrap();
    let bytes = format!("  {}\n", String::from_utf8(plan.lock_bytes).unwrap()).into_bytes();
    assert_eq!(replay_requests(&bytes).unwrap()[0].name, "a");
    assert_eq!(plan_ci(&bytes, &[candidate(&a)]).unwrap().lock_bytes, bytes);
    let mut lock = LockFile::decode(&bytes).unwrap();
    lock.packages.get_mut("a").unwrap().version = Some("2.0.0".into());
    assert!(matches!(
        plan_ci(&lock.canonical_bytes().unwrap(), &[candidate(&a)]),
        Err(PlanError::LockMismatch(_))
    ));
    assert!(plan_ci(&bytes, &[]).is_err());
}

#[test]
fn replay_pins_are_independent_and_requests_are_sorted() {
    let (_z_dir, z) = inspect("z", &[]);
    let (_a_dir, a) = inspect("a", &[]);
    let plan = plan_upsert(&LockFile::default(), &[candidate(&z), candidate(&a)]).unwrap();
    let original = plan.lock.clone();
    let requests = replay_requests(&plan.lock_bytes).unwrap();
    assert_eq!(
        requests
            .iter()
            .map(|entry| entry.name.as_str())
            .collect::<Vec<_>>(),
        ["a", "z"]
    );
    let mut wrong_digest = plan.lock.clone();
    wrong_digest
        .packages
        .get_mut("a")
        .unwrap()
        .integrity
        .as_mut()
        .unwrap()
        .digest = format!("sha256:{}", "f".repeat(64));
    assert!(matches!(
        plan_ci(
            &wrong_digest.canonical_bytes().unwrap(),
            &[candidate(&z), candidate(&a)]
        ),
        Err(PlanError::LockMismatch(_))
    ));
    let mut wrong_kind = plan.lock.clone();
    wrong_kind.packages.get_mut("a").unwrap().kind = PackageKind::Plugin;
    assert!(matches!(
        plan_ci(
            &wrong_kind.canonical_bytes().unwrap(),
            &[candidate(&z), candidate(&a)]
        ),
        Err(PlanError::LockMismatch(_))
    ));
    let mut wrong_source = candidate(&a);
    wrong_source.source.reference = Some("different-source".into());
    assert!(matches!(
        plan_ci(&plan.lock_bytes, &[candidate(&z), wrong_source]),
        Err(PlanError::LockMismatch(_))
    ));
    assert_eq!(plan.lock, original);
}

#[test]
fn plugin_only_uses_manifest_id() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(
        dir.path().join("noko-plugin.toml"),
        "id = \"plugin-id\"\nname = \"Display Name\"\nversion = \"1.0.0\"\n",
    )
    .unwrap();
    let inspected = integrity::inspect_package(&dir.path().canonicalize().unwrap()).unwrap();
    let plan = plan_upsert(&LockFile::default(), &[candidate(&inspected)]).unwrap();
    assert!(plan.lock.packages.contains_key("plugin-id"));
    assert!(!plan.lock.packages.contains_key("Display Name"));
    assert!(plan_ci(&plan.lock_bytes, &[candidate(&inspected)]).is_ok());
}
