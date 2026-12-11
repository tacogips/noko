#![cfg(unix)]
use noko_flock::LockRegistry;
use noko_registry::{
    activation::{ActivationRecord, ActivationStore, OriginId},
    mutable::{MutableError, MutableRegistrationPhase as Phase, MutableRegistry},
    reglock::Held,
    service::RegistryService,
};
use std::{cell::Cell, fs, os::unix::fs::PermissionsExt, path::PathBuf};

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    registry: PathBuf,
    candidate: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let candidate = base.join("candidate");
        for path in [
            registry.join(".registry-state/locks"),
            registry.join(".registry-state/transactions"),
            registry.join("adjacent"),
            candidate.clone(),
            base.join("history"),
        ] {
            fs::create_dir_all(&path).unwrap();
        }
        for path in [
            registry.join(".registry-state"),
            registry.join(".registry-state/transactions"),
        ] {
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::write(
            registry.join("adjacent/workflow.json"),
            br#"{"id":"adjacent"}"#,
        )
        .unwrap();
        fs::write(
            candidate.join("workflow.json"),
            br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        fs::write(candidate.join("asset"), b"asset").unwrap();
        Self {
            _temp: temp,
            base,
            registry,
            candidate,
        }
    }
    fn store(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.base.clone(),
            self.base.join("history"),
        )
    }
    fn origin(&self) -> OriginId {
        OriginId::derive(
            "user",
            "workflow",
            "mutable",
            "sample",
            "sample",
            &self.registry.join("sample").to_string_lossy(),
        )
    }
    fn activation(&self) -> Option<ActivationRecord> {
        let store = ActivationStore::new(self.base.join("workflow-state"));
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &store.lock_path())
            .unwrap();
        store.record(&held, &self.origin()).unwrap()
    }
    fn count(&self, path: &str) -> usize {
        fs::read_dir(self.registry.join(".registry-state").join(path))
            .unwrap()
            .count()
    }
}
fn inactive() -> Option<ActivationRecord> {
    Some(ActivationRecord {
        reason: "chosen".into(),
    })
}

fn riela_journal() -> serde_json::Value {
    serde_json::from_slice(include_bytes!(
        "../../../../testdata/golden/interop/c-registry/prepared/interrupted/.registry-state/transactions/capture-registry.json"
    ))
    .unwrap()
}

fn write_private_journal(f: &Fixture, name: &str, journal: &serde_json::Value) {
    let state = f.registry.join(".registry-state");
    for directory in ["staging", "backups"] {
        fs::create_dir_all(state.join(directory)).unwrap();
        fs::set_permissions(state.join(directory), fs::Permissions::from_mode(0o700)).unwrap();
    }
    let path = state.join("transactions").join(name);
    fs::write(&path, serde_json::to_vec(journal).unwrap()).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

#[test]
fn riela_recovery_rejects_multiple_journals_explicitly() {
    let f = Fixture::new();
    let mut other = riela_journal();
    other["workflowId"] = "other".into();
    other["destinationPath"] = "other".into();
    let id = other["transactionId"].as_str().unwrap();
    other["backupPath"] = format!(".registry-state/backups/other/{id}").into();
    write_private_journal(&f, "capture-registry.json", &riela_journal());
    write_private_journal(&f, "other.json", &other);
    assert!(matches!(
        f.store().open("adjacent", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
}

#[test]
fn riela_recovery_rejects_journal_without_original_explicitly() {
    let f = Fixture::new();
    let mut journal = riela_journal();
    journal["hadOriginal"] = false.into();
    journal["backupPath"] = serde_json::Value::Null;
    write_private_journal(&f, "capture-registry.json", &journal);
    assert!(matches!(
        f.store().open("adjacent", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
}
#[test]
fn registration_service_publishes_revision_and_preserves_neighbors() {
    let f = Fixture::new();
    let result = RegistryService::new(f.store())
        .register("sample", &f.candidate, inactive(), &|_| true)
        .unwrap();
    assert_eq!(result.workflow_id.as_str(), "sample");
    assert_eq!(result.origin_id, f.origin().0);
    assert_eq!(
        result.definition_revision,
        f.store()
            .open("sample", &|_| true)
            .unwrap()
            .definition_revision
    );
    assert!(
        serde_json::to_value(&result)
            .unwrap()
            .get("definition_revision")
            .is_none()
    );
    assert_eq!(f.activation(), inactive());
    assert_eq!(fs::read(f.registry.join("sample/asset")).unwrap(), b"asset");
    assert!(f.store().open("adjacent", &|_| true).is_ok());
    assert_eq!(f.count("transactions"), 0);
    assert_eq!(f.count("staging"), 0);
    assert!(matches!(
        f.store().register("sample", &f.candidate, None, &|_| true),
        Err(MutableError::RegistryConflict)
    ));
    assert!(matches!(
        f.store().register("../bad", &f.candidate, None, &|_| true),
        Err(MutableError::Invalid)
    ));
    assert_eq!(fs::read(f.registry.join("sample/asset")).unwrap(), b"asset");
}
#[test]
fn registration_reopens_each_boundary_and_cleans_evidence() {
    for phase in [
        Phase::Staging,
        Phase::StageCopied,
        Phase::Prepared,
        Phase::Publishing,
        Phase::Renamed,
        Phase::Published,
        Phase::ActivationApplied,
    ] {
        let f = Fixture::new();
        let reached = Cell::new(false);
        assert!(
            f.store()
                .register_with_hook("sample", &f.candidate, inactive(), &|_| true, &|p| {
                    if p == phase {
                        reached.set(true);
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                })
                .is_err()
        );
        assert!(reached.get(), "phase {phase:?}");
        assert_eq!(f.count("transactions"), 1);
        let published = matches!(
            phase,
            Phase::Renamed | Phase::Published | Phase::ActivationApplied
        );
        assert_eq!(f.registry.join("sample").exists(), published);
        assert!(f.store().open("adjacent", &|_| true).is_ok());
        assert_eq!(f.registry.join("sample").exists(), published);
        assert_eq!(f.activation(), if published { inactive() } else { None });
        assert_eq!(f.count("transactions"), 0);
        assert_eq!(f.count("staging"), 0);
        assert_eq!(f.count("retirement"), 0);
        assert!(f.store().open("adjacent", &|_| true).is_ok());
    }
}
#[test]
fn registration_recovery_rejects_live_digest_mismatch() {
    let f = Fixture::new();
    let reached = Cell::new(false);
    assert!(
        f.store()
            .register_with_hook("sample", &f.candidate, inactive(), &|_| true, &|p| {
                if p == Phase::Renamed {
                    reached.set(true);
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            })
            .is_err()
    );
    assert!(reached.get());
    fs::write(f.registry.join("sample/asset"), b"tampered").unwrap();
    assert!(matches!(
        f.store().open("adjacent", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(
        fs::read(f.registry.join("sample/asset")).unwrap(),
        b"tampered"
    );
    assert_eq!(f.count("transactions"), 1);
    assert_eq!(f.activation(), None);
}
#[test]
fn registration_rejects_invalid_candidate_without_publication() {
    let f = Fixture::new();
    fs::write(f.candidate.join("workflow.json"), br#"{"id":"wrong"}"#).unwrap();
    assert!(
        f.store()
            .register("sample", &f.candidate, None, &|_| true)
            .is_err()
    );
    assert!(!f.registry.join("sample").exists());
    assert_eq!(f.count("transactions"), 0);
    assert_eq!(f.count("staging"), 0);
}

#[test]
fn registration_rejects_impossible_workflow_ids_before_mutation() {
    use noko_fsafe::{FileKind, Root};

    let f = Fixture::new();
    let root = Root::open(&f.base, true, None).unwrap();
    let snapshot = || {
        root.inventory()
            .unwrap()
            .into_iter()
            .map(|entry| {
                let stat = root.stat_at(&entry.path).unwrap();
                let bytes = (entry.info.kind == FileKind::Regular)
                    .then(|| root.read_file(&entry.path, 1024).unwrap());
                (entry.path, stat, bytes)
            })
            .collect::<Vec<_>>()
    };
    let before = snapshot();
    let base = root.stat_at("").unwrap();
    for id in [".bad", "../x"] {
        assert!(
            matches!(
                f.store().register(id, &f.candidate, inactive(), &|_| true),
                Err(MutableError::Invalid)
            ),
            "unexpected result for {id}"
        );
        assert_eq!(snapshot(), before, "fixture changed for {id}");
        assert_eq!(root.stat_at("").unwrap(), base);
    }
    assert!(!f.registry.join(".bad").exists());
    assert!(!f.base.join("x").exists());
    assert!(!f.registry.join(".registry-state/staging").exists());
    assert_eq!(f.count("transactions"), 0);
}

#[test]
fn registration_validates_shared_node_references_in_adjacent_capture() {
    let f = Fixture::new();
    fs::write(
        f.registry.join("adjacent/workflow.json"),
        br#"{"id":"adjacent","nodeRegistry":[{"id":"base","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    fs::write(
        f.registry.join("adjacent/node.json"),
        br#"{"nodeType":"agent"}"#,
    )
    .unwrap();
    fs::write(f.candidate.join("workflow.json"), br#"{"id":"sample","nodeRegistry":[{"id":"local","nodeRef":{"workflowId":"adjacent","nodeId":"base"}}]}"#).unwrap();
    f.store()
        .register("sample", &f.candidate, None, &|_| true)
        .unwrap();
    assert!(f.store().open("sample", &|_| true).is_ok());
    let g = Fixture::new();
    fs::write(g.candidate.join("workflow.json"), br#"{"id":"sample","nodeRegistry":[{"id":"local","nodeRef":{"workflowId":"missing","nodeId":"base"}}]}"#).unwrap();
    assert!(
        g.store()
            .register("sample", &g.candidate, None, &|_| true)
            .is_err()
    );
    assert!(!g.registry.join("sample").exists());
    assert_eq!(g.count("transactions"), 0);
}
#[test]
fn registration_recovery_never_clobbers_unrelated_destination() {
    let f = Fixture::new();
    assert!(
        f.store()
            .register_with_hook("sample", &f.candidate, inactive(), &|_| true, &|phase| {
                if phase == Phase::Publishing {
                    fs::create_dir(f.registry.join("sample")).unwrap();
                    fs::write(f.registry.join("sample/workflow.json"), b"unrelated").unwrap();
                    return Err(MutableError::Invalid);
                }
                Ok(())
            })
            .is_err()
    );
    assert!(matches!(
        f.store().open("adjacent", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(
        fs::read(f.registry.join("sample/workflow.json")).unwrap(),
        b"unrelated"
    );
    assert_eq!(f.count("transactions"), 1);
    assert_eq!(f.count("staging"), 1);
}

#[test]
fn registration_respects_explicit_activation_and_prior_record_on_rollback() {
    for phase in [None, Some(Phase::Prepared), Some(Phase::Renamed)] {
        let f = Fixture::new();
        let state = f.base.join("workflow-state");
        fs::create_dir(&state).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
        let store = ActivationStore::new(&state);
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &store.lock_path())
            .unwrap();
        store.set(&held, f.origin(), inactive()).unwrap();
        drop(held);
        let result =
            f.store()
                .register_with_hook("sample", &f.candidate, None, &|_| true, &|current| {
                    if Some(current) == phase {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                });
        assert_eq!(result.is_err(), phase.is_some());
        assert!(f.store().open("adjacent", &|_| true).is_ok());
        assert_eq!(
            f.activation(),
            if phase == Some(Phase::Prepared) {
                inactive()
            } else {
                None
            }
        );
    }
}

#[test]
fn registration_recovers_partial_owned_stage_through_public_read() {
    let f = Fixture::new();
    let reached = Cell::new(false);
    assert!(
        f.store()
            .register_with_hook("sample", &f.candidate, inactive(), &|_| true, &|phase| {
                if phase == Phase::StageCopied {
                    reached.set(true);
                    Err(MutableError::Invalid)
                } else {
                    Ok(())
                }
            })
            .is_err()
    );
    assert!(reached.get());
    let staged = fs::read_dir(f.registry.join(".registry-state/staging"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    fs::remove_file(staged.join("workflow.json")).unwrap();
    assert!(f.store().open("adjacent", &|_| true).is_ok());
    assert!(!f.registry.join("sample").exists());
    assert_eq!(f.activation(), None);
    for dir in ["transactions", "staging", "retirement"] {
        assert_eq!(f.count(dir), 0);
    }
}

#[test]
fn registration_and_replacement_reject_derived_workflows_actionably() {
    let f = Fixture::new();
    let plain = fs::read(f.candidate.join("workflow.json")).unwrap();
    let derived = br#"{"workflowId":"sample","extends":{"workflowId":"adjacent"}}"#;
    fs::write(f.candidate.join("workflow.json"), derived).unwrap();
    let error = f
        .store()
        .register("sample", &f.candidate, None, &|_| true)
        .unwrap_err();
    assert!(matches!(error, MutableError::DerivedUnsupported), "{error}");
    assert!(error.to_string().contains("--workflow-definition-dir"));
    assert!(!f.registry.join("sample").exists());
    assert_eq!(f.count("transactions"), 0);
    assert_eq!(f.count("staging"), 0);

    fs::write(f.candidate.join("workflow.json"), &plain).unwrap();
    f.store()
        .register("sample", &f.candidate, None, &|_| true)
        .unwrap();
    fs::write(f.candidate.join("workflow.json"), derived).unwrap();
    let error = f
        .store()
        .replace("sample", &f.candidate, &|_| true)
        .unwrap_err();
    assert!(matches!(error, MutableError::DerivedUnsupported), "{error}");
    assert_eq!(
        fs::read(f.registry.join("sample/workflow.json")).unwrap(),
        plain
    );
}
