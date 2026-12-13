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
    let deps = deps
        .iter()
        .map(|d| format!("\"{d}\""))
        .collect::<Vec<_>>()
        .join(",");
    inspect_with(name, &deps, None)
}
/// `deps` is the raw content of the manifest's dependency array.
fn inspect_with(
    name: &str,
    deps: &str,
    registry: Option<&str>,
) -> (tempfile::TempDir, integrity::PackageInspection) {
    let temp = tempfile::tempdir().unwrap();
    let registry = registry.map_or_else(String::new, |r| format!(r#""registry":"{r}","#));
    let manifest = |digest: &str| {
        format!(
            r#"{{"name":"{name}","version":"1.0.0","kind":"workflow",{registry}"dependencies":[{deps}],"integrity":{{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"{digest}"}}}}"#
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

fn acquired(inspection: &integrity::PackageInspection) -> Candidate<'_> {
    Candidate {
        registry: Some("default".into()),
        ..candidate(inspection)
    }
}

#[test]
fn required_registry_is_satisfied_by_dependency_manifest_registry() {
    const URL: &str = "https://github.com/example/registry";
    let dependency_object = format!(r#"{{"packageId":"b","registry":"{URL}"}}"#);
    let (_a_dir, a) = inspect_with("a", &dependency_object, None);
    let (_b_dir, b) = inspect_with("b", "", Some(URL));
    let plan = plan_upsert(&LockFile::default(), &[acquired(&a), acquired(&b)]).unwrap();
    assert_eq!(plan.lock.packages["b"].registry.as_deref(), Some("default"));
    assert!(plan_ci(&plan.lock_bytes, &[acquired(&a), acquired(&b)]).is_ok());

    for declared in [None, Some("https://github.com/example/other")] {
        let (_dir, other) = inspect_with("b", "", declared);
        assert!(matches!(
            plan_upsert(&LockFile::default(), &[acquired(&a), acquired(&other)]),
            Err(PlanError::Conflict(name)) if name == "b"
        ));
    }
}

fn on_branch<'a>(inspection: &'a integrity::PackageInspection, branch: &str) -> Candidate<'a> {
    Candidate {
        branch: Some(branch.into()),
        ..candidate(inspection)
    }
}

#[test]
fn lock_records_the_acquired_branch_and_omits_an_absent_one() {
    let (_a_dir, a) = inspect("a", &[]);
    let (_b_dir, b) = inspect("b", &[]);
    let plan = plan_upsert(
        &LockFile::default(),
        &[candidate(&a), on_branch(&b, "release")],
    )
    .unwrap();
    let value: serde_json::Value = serde_json::from_slice(&plan.lock_bytes).unwrap();
    assert_eq!(value["packages"]["b"]["branch"], "release");
    assert!(value["packages"]["a"].get("branch").is_none());
    let decoded = LockFile::decode(&plan.lock_bytes).unwrap();
    assert_eq!(decoded.packages["b"].branch.as_deref(), Some("release"));
    assert!(plan_ci(&plan.lock_bytes, &[candidate(&a), candidate(&b)]).is_ok());
}

#[test]
fn a_branch_pin_binds_acquired_but_not_installed_dependencies() {
    let pin = |branch: &str| format!(r#"{{"packageId":"b","branch":"{branch}"}}"#);
    let (_a_dir, a) = inspect_with("a", &pin("release"), None);
    let (_c_dir, c) = inspect_with("c", &pin("next"), None);
    let (_b_dir, b) = inspect("b", &[]);
    // Acquired in this plan: the pin must match what was acquired.
    for conflicting in [candidate(&b), on_branch(&b, "next")] {
        assert!(matches!(
            plan_upsert(&LockFile::default(), &[candidate(&a), conflicting]),
            Err(PlanError::Conflict(name)) if name == "b"
        ));
    }
    // Two acquired pins cannot both be met by one acquisition.
    assert!(matches!(
        plan_upsert(
            &LockFile::default(),
            &[candidate(&a), candidate(&c), on_branch(&b, "release")]
        ),
        Err(PlanError::Conflict(name)) if name == "b"
    ));
    // Installed: a new or changed pin is accepted and the record is retained.
    let installed = plan_upsert(
        &LockFile::default(),
        &[candidate(&a), on_branch(&b, "release")],
    )
    .unwrap();
    let plan = plan_upsert(&installed.lock, &[candidate(&c)]).unwrap();
    assert_eq!(plan.lock.packages["b"].branch.as_deref(), Some("release"));
}
