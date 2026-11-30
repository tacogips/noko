#![cfg(unix)]

#[path = "consolidation_delete/predecessor_case.rs"]
mod predecessor_case;

use noko_flock::LockRegistry;
use noko_registry::{
    activation::{ActivationRecord, ActivationStore, OriginId},
    catalog::{Catalog, CatalogError, WorkflowQuery, WorkflowScope},
    coordinator::consolidate::{
        ConsolidationPhase as Phase, DeleteConsolidation, DeleteConsolidationEvent as Event,
    },
    mutable::{MutableError, MutableRegistry},
    reglock::Held,
    service::RegistryService,
};
use std::{
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
};

const REPLACEMENT: &[u8] = br#"{"id":"replacement","nodes":[{"id":"run","kind":"agent"}]}"#;
const SOURCES: [&str; 2] = ["alpha", "beta"];

#[test]
fn delete_rejects_direct_and_transitive_retiring_inheritance() {
    for transitive in [false, true] {
        let f = Fixture::new();
        let sources = f.sources();
        let candidate = if transitive {
            let survivor = f.registry.join("survivor");
            fs::create_dir(&survivor).unwrap();
            fs::write(
                survivor.join("workflow.json"),
                br#"{"id":"survivor","extends":"alpha"}"#,
            )
            .unwrap();
            br#"{"id":"replacement","extends":"survivor"}"#.as_slice()
        } else {
            br#"{"id":"replacement","extends":"alpha"}"#.as_slice()
        };
        fs::write(f.candidate.join("workflow.json"), candidate).unwrap();
        let originals =
            SOURCES.map(|name| fs::read(f.registry.join(name).join("workflow.json")).unwrap());
        assert!(f.service().consolidate_delete(f.request(&sources)).is_err());
        assert!(!f.registry.join("replacement").exists());
        for (name, original) in SOURCES.iter().zip(originals) {
            assert_eq!(
                fs::read(f.registry.join(name).join("workflow.json")).unwrap(),
                original
            );
        }
        f.assert_clean();
    }
}

#[test]
fn delete_accepts_inheritance_from_a_surviving_workflow() {
    let f = Fixture::new();
    let sources = f.sources();
    let survivor = f.registry.join("survivor");
    fs::create_dir(&survivor).unwrap();
    fs::write(
        survivor.join("workflow.json"),
        br#"{"id":"survivor","nodes":[]}"#,
    )
    .unwrap();
    fs::write(
        f.candidate.join("workflow.json"),
        br#"{"id":"replacement","extends":"survivor"}"#,
    )
    .unwrap();
    f.service().consolidate_delete(f.request(&sources)).unwrap();
    assert!(survivor.is_dir());
    assert!(f.registry.join("replacement").is_dir());
    assert!(SOURCES.iter().all(|name| !f.registry.join(name).exists()));
    f.assert_clean();
}

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
    home: PathBuf,
    project: PathBuf,
    registry: PathBuf,
    candidate: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let f = Self {
            _temp: temp,
            home: root.join("home"),
            project: root.join("project"),
            registry: root.join("home/temporary-workflows"),
            candidate: root.join("candidate"),
            root,
        };
        for folder in [
            f.project.clone(),
            f.home.join("history"),
            f.registry.join(".registry-state/locks"),
            f.registry.join(".registry-state/transactions"),
            f.candidate.clone(),
        ] {
            fs::create_dir_all(folder).unwrap();
        }
        for folder in [".registry-state", ".registry-state/transactions"] {
            fs::set_permissions(f.registry.join(folder), fs::Permissions::from_mode(0o700))
                .unwrap();
        }
        for name in SOURCES {
            let path = f.registry.join(name);
            fs::create_dir(&path).unwrap();
            fs::write(
                path.join("workflow.json"),
                format!(r#"{{"id":"{name}","nodes":[{{"id":"run","kind":"agent"}}]}}"#),
            )
            .unwrap();
            fs::write(path.join("untouched.txt"), name).unwrap();
        }
        fs::write(f.candidate.join("workflow.json"), REPLACEMENT).unwrap();
        f
    }

    fn owner(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.root.clone(),
            self.home.join("history"),
        )
    }

    fn service(&self) -> RegistryService {
        RegistryService::with_catalog(
            self.owner(),
            Catalog::new(self.project.clone(), self.home.clone(), self.owner()),
        )
    }

    fn sources(&self) -> [WorkflowQuery; 2] {
        SOURCES.map(|name| self.exact(name))
    }

    fn exact(&self, name: &str) -> WorkflowQuery {
        let mut query = query(name);
        query.origin_id = Some(self.service().resolve(&query).unwrap().candidate.origin_id);
        query
    }

    fn request<'a>(&'a self, sources: &'a [WorkflowQuery]) -> DeleteConsolidation<'a> {
        DeleteConsolidation {
            sources,
            replacement_id: "replacement",
            replacement: &self.candidate,
            replacement_activation: None,
        }
    }

    fn transaction(&self) -> PathBuf {
        self.registry.join(".registry-state/consolidation")
    }

    fn journal(&self) -> PathBuf {
        self.transaction().join("pending.json")
    }

    fn backup(&self, query: &WorkflowQuery) -> PathBuf {
        self.transaction().join("backups").join(origin(query))
    }

    fn stop_at(&self, request: DeleteConsolidation<'_>, expected: Event) {
        let mut reached = false;
        let result = self
            .service()
            .consolidate_delete_with_hook(request, |event| {
                if event == expected {
                    reached = true;
                    return Err(MutableError::WouldBlock);
                }
                Ok(())
            });
        assert!(reached, "did not reach {expected:?}: {result:?}");
        assert!(matches!(
            result,
            Err(CatalogError::Mutable(MutableError::WouldBlock))
        ));
        assert!(self.journal().is_file());
    }

    fn set_activation(&self, origin_id: &str, reason: &str) {
        let root = self.home.join("workflow-state");
        fs::create_dir_all(&root).unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        let store = ActivationStore::new(root);
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &store.lock_path())
            .unwrap();
        store
            .set(&held, OriginId(origin_id.into()), Some(activation(reason)))
            .unwrap();
    }

    fn activation(&self, origin_id: &str) -> Option<ActivationRecord> {
        let store = ActivationStore::new(self.home.join("workflow-state"));
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &store.lock_path())
            .unwrap();
        store.record(&held, &OriginId(origin_id.into())).unwrap()
    }

    fn assert_clean(&self) {
        assert!(!self.journal().exists());
        for dir in ["staging", "retirement", "backups"] {
            assert_eq!(
                fs::read_dir(self.transaction().join(dir)).unwrap().count(),
                0
            );
        }
    }

    fn before_snapshot(&self, name: &str) -> serde_json::Value {
        let snapshots = self
            .home
            .join("history/.noko/workflow-history")
            .join(name)
            .join("snapshots");
        let mut entries = fs::read_dir(snapshots).unwrap();
        let path = entries.next().unwrap().unwrap().path();
        assert!(
            path.file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("registry-before-")
        );
        assert!(entries.next().is_none());
        let manifest = fs::read(path.join("manifest.json")).unwrap();
        let checksum = fs::read_to_string(path.join("manifest.sha256")).unwrap();
        assert_eq!(
            checksum,
            format!("{}\n", noko_registry::wfhistory::chunks::sha256(&manifest))
        );
        let value: serde_json::Value = serde_json::from_slice(&manifest).unwrap();
        assert_eq!(
            value["target"]["ownershipRoot"],
            self.registry.join(name).to_str().unwrap()
        );
        value
    }
}

fn query(name: &str) -> WorkflowQuery {
    WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: name.into(),
        origin_id: None,
        include_deactivated: true,
    }
}

fn origin(query: &WorkflowQuery) -> &str {
    query.origin_id.as_deref().unwrap()
}

fn activation(reason: &str) -> ActivationRecord {
    ActivationRecord {
        reason: reason.into(),
    }
}

fn inode(path: &Path) -> u64 {
    fs::metadata(path).unwrap().ino()
}

#[test]
fn public_delete_keeps_before_history_and_removes_exact_mutable_sources() {
    let f = Fixture::new();
    fs::write(
        f.registry.join("beta/workflow.json"),
        br#"{"id":"beta","nodeRegistry":[{"id":"base","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    fs::write(
        f.registry.join("beta/node.json"),
        br#"{"nodeType":"agent"}"#,
    )
    .unwrap();
    fs::write(
        f.registry.join("alpha/workflow.json"),
        br#"{"id":"alpha","nodeRegistry":[{"id":"local","nodeRef":{"workflowId":"beta","nodeId":"base"}}]}"#,
    ).unwrap();
    let sources = f.sources();
    f.set_activation(origin(&sources[0]), "preserve in history");
    let shadow = f.project.join(".noko/workflows/alpha");
    fs::create_dir_all(&shadow).unwrap();
    fs::write(
        shadow.join("workflow.json"),
        br#"{"id":"alpha","nodes":[]}"#,
    )
    .unwrap();

    let mut request = f.request(&sources);
    request.replacement_activation = Some(activation("replacement hold"));
    let result = f.service().consolidate_delete(request).unwrap();
    assert_eq!(
        f.activation(&result.origin_id),
        Some(activation("replacement hold"))
    );
    assert_eq!(
        f.service().fetch(&query("replacement")).unwrap().1,
        REPLACEMENT
    );
    assert!(f.service().fetch(&query("alpha")).is_ok());
    assert!(shadow.is_dir());
    for source in &sources {
        assert!(!f.registry.join(&source.name).exists());
        assert_eq!(f.activation(origin(source)), None);
    }
    let alpha = f.before_snapshot("alpha");
    assert!(
        alpha["files"]
            .as_array()
            .unwrap()
            .iter()
            .any(|entry| { entry["relativePath"] == ".noko-shared-nodes/beta/node.json" })
    );
    f.before_snapshot("beta");
    f.assert_clean();
}

#[test]
fn delete_consolidation_rejects_immutable_sources_before_prepared() {
    let f = Fixture::new();
    let immutable = f.project.join(".noko/workflows/immutable");
    fs::create_dir_all(&immutable).unwrap();
    fs::write(
        immutable.join("workflow.json"),
        br#"{"id":"immutable","nodes":[]}"#,
    )
    .unwrap();
    let sources = [f.exact("alpha"), f.exact("immutable")];
    assert!(matches!(
        f.service().consolidate_delete(f.request(&sources)),
        Err(CatalogError::InvalidSource)
    ));
    assert!(!f.journal().exists());
    assert!(!f.registry.join("replacement").exists());
    assert!(f.registry.join("alpha/workflow.json").is_file());
    assert!(immutable.join("workflow.json").is_file());
}

#[test]
fn delete_consolidation_recovers_all_four_phases_through_ordinary_apis() {
    for phase in [
        Phase::Prepared,
        Phase::ReplacementPublished,
        Phase::RetiringSources,
        Phase::Committed,
    ] {
        let f = Fixture::new();
        let sources = f.sources();
        let original = SOURCES.map(|name| inode(&f.registry.join(name)));
        f.stop_at(f.request(&sources), Event::Phase(phase));
        if phase == Phase::Prepared {
            assert!(f.service().fetch(&query("alpha")).is_ok());
            assert!(!f.registry.join("replacement").exists());
            assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), original);
        } else {
            assert!(f.owner().open("replacement", &|_| true).is_ok());
            for name in SOURCES {
                assert!(!f.registry.join(name).exists());
                f.before_snapshot(name);
            }
        }
        f.assert_clean();
    }
}

#[test]
fn partial_delete_retirement_replays_through_catalog() {
    let f = Fixture::new();
    let sources = f.sources();
    let first = inode(&f.registry.join("alpha"));
    f.stop_at(f.request(&sources), Event::SourceBackedUp("alpha".into()));
    assert!(!f.registry.join("alpha").exists());
    assert_eq!(inode(&f.backup(&sources[0])), first);
    assert!(f.registry.join("beta").exists());
    f.before_snapshot("alpha");
    f.before_snapshot("beta");
    assert_eq!(
        f.service().fetch(&query("replacement")).unwrap().1,
        REPLACEMENT
    );
    assert!(!f.registry.join("beta").exists());
    f.assert_clean();
}

#[test]
fn missing_later_replacement_restores_partial_or_committed_delete_and_prior_activation() {
    for event in [
        Event::SourceBackedUp("alpha".into()),
        Event::Phase(Phase::Committed),
    ] {
        let f = Fixture::new();
        let sources = f.sources();
        let original = SOURCES.map(|name| inode(&f.registry.join(name)));
        f.set_activation(origin(&sources[0]), "unmodified alpha");
        f.set_activation(origin(&sources[1]), "unmodified beta");
        let mut request = f.request(&sources);
        request.replacement_activation = Some(activation("temporary hold"));
        f.stop_at(request, event);
        let replacement_origin = serde_json::from_slice::<serde_json::Value>(
            &fs::read(f.journal()).unwrap(),
        )
        .unwrap()["record"]["origin"]
            .as_str()
            .unwrap()
            .to_owned();
        fs::rename(f.registry.join("replacement"), f.root.join("missing")).unwrap();
        assert!(f.service().fetch(&query("beta")).is_ok());
        assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), original);
        assert_eq!(
            f.activation(origin(&sources[0])),
            Some(activation("unmodified alpha"))
        );
        assert_eq!(
            f.activation(origin(&sources[1])),
            Some(activation("unmodified beta"))
        );
        assert_eq!(f.activation(&replacement_origin), None);
        for name in SOURCES {
            assert_eq!(
                fs::read(f.registry.join(name).join("untouched.txt")).unwrap(),
                name.as_bytes()
            );
            f.before_snapshot(name);
        }
        f.assert_clean();
    }
}

#[test]
fn restartable_delete_cleanup_accepts_an_identity_bound_partially_removed_tree() {
    let f = Fixture::new();
    let sources = f.sources();
    let expected = inode(&f.registry.join("alpha"));
    f.stop_at(f.request(&sources), Event::BackupRetired("alpha".into()));
    let retired = f.transaction().join("retirement").join(origin(&sources[0]));
    assert_eq!(inode(&retired), expected);
    assert!(!f.backup(&sources[0]).exists());
    fs::remove_file(retired.join("workflow.json")).unwrap();
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    assert!(!retired.exists());
    assert!(!f.backup(&sources[1]).exists());
    f.assert_clean();
}

#[test]
fn wrong_or_missing_backup_fails_closed_before_any_other_retirement() {
    for missing in [false, true] {
        let f = Fixture::new();
        let sources = f.sources();
        f.set_activation(origin(&sources[1]), "retain beta");
        f.stop_at(f.request(&sources), Event::SourceBackedUp("alpha".into()));
        let backup = f.backup(&sources[0]);
        if missing {
            fs::rename(&backup, f.root.join("displaced")).unwrap();
        } else {
            fs::write(backup.join("untouched.txt"), b"mismatched").unwrap();
        }
        let journal = fs::read(f.journal()).unwrap();
        assert!(matches!(
            f.service().fetch(&query("replacement")),
            Err(CatalogError::Mutable(MutableError::RecoveryRequired))
        ));
        assert_eq!(fs::read(f.journal()).unwrap(), journal);
        assert_eq!(
            fs::read(f.registry.join("beta/untouched.txt")).unwrap(),
            b"beta"
        );
        assert!(!f.backup(&sources[1]).exists());
        assert_eq!(
            f.activation(origin(&sources[1])),
            Some(activation("retain beta"))
        );
        assert_eq!(
            fs::read(f.registry.join("replacement/workflow.json")).unwrap(),
            REPLACEMENT
        );
    }
}

#[test]
fn later_roll_back_resumes_after_an_exact_source_was_restored() {
    let f = Fixture::new();
    let sources = f.sources();
    let original = SOURCES.map(|name| inode(&f.registry.join(name)));
    f.set_activation(origin(&sources[0]), "prior alpha");
    f.set_activation(origin(&sources[1]), "prior beta");
    f.stop_at(f.request(&sources), Event::SourceBackedUp("beta".into()));
    fs::rename(f.registry.join("replacement"), f.root.join("missing")).unwrap();
    fs::rename(f.backup(&sources[1]), f.registry.join("beta")).unwrap();

    assert!(f.owner().open("alpha", &|_| true).is_ok());
    assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), original);
    assert_eq!(
        f.activation(origin(&sources[0])),
        Some(activation("prior alpha"))
    );
    assert_eq!(
        f.activation(origin(&sources[1])),
        Some(activation("prior beta"))
    );
    f.assert_clean();
}

#[test]
fn cleanup_rechecks_the_replacement_before_removing_a_rollback_source() {
    let f = Fixture::new();
    let sources = f.sources();
    let original = SOURCES.map(|name| inode(&f.registry.join(name)));
    let result = f
        .service()
        .consolidate_delete_with_hook(f.request(&sources), |event| {
            if event == Event::BackupRetired("alpha".into()) {
                fs::rename(f.registry.join("replacement"), f.root.join("missing")).unwrap();
            }
            Ok(())
        });
    assert!(matches!(
        result,
        Err(CatalogError::Mutable(MutableError::RecoveryRequired))
    ));
    let retired = f.transaction().join("retirement").join(origin(&sources[0]));
    assert_eq!(fs::read(retired.join("untouched.txt")).unwrap(), b"alpha");
    assert_eq!(inode(&retired), original[0]);
    assert!(f.owner().open("alpha", &|_| true).is_ok());
    assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), original);
    f.assert_clean();
}

#[test]
fn missing_replacement_and_partial_cleanup_preserve_remaining_rollback_evidence() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(f.request(&sources), Event::BackupRetired("alpha".into()));
    let retired = f.transaction().join("retirement").join(origin(&sources[0]));
    fs::remove_file(retired.join("untouched.txt")).unwrap();
    fs::rename(f.registry.join("replacement"), f.root.join("missing")).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    for _ in 0..2 {
        assert!(matches!(
            f.owner().open("alpha", &|_| true),
            Err(MutableError::RecoveryRequired)
        ));
        assert_eq!(fs::read(f.journal()).unwrap(), journal);
        assert!(retired.join("workflow.json").is_file());
        assert_eq!(
            fs::read(f.backup(&sources[1]).join("untouched.txt")).unwrap(),
            b"beta"
        );
        assert!(!f.registry.join("alpha").exists());
        assert!(!f.registry.join("beta").exists());
    }
}

#[test]
fn contradictory_backup_and_live_names_block_recovery() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(f.request(&sources), Event::SourceBackedUp("alpha".into()));
    let live = f.registry.join("alpha");
    fs::create_dir(&live).unwrap();
    fs::copy(
        f.backup(&sources[0]).join("workflow.json"),
        live.join("workflow.json"),
    )
    .unwrap();
    let journal = fs::read(f.journal()).unwrap();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert!(live.join("workflow.json").is_file());
    assert!(f.backup(&sources[0]).join("workflow.json").is_file());
    assert!(f.registry.join("beta").exists());
}

#[test]
fn missing_before_delete_snapshot_stops_retirement_before_source_moves() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(f.request(&sources), Event::SourceBackedUp("alpha".into()));
    let snapshots = f.home.join("history/.noko/workflow-history/beta/snapshots");
    let displaced = f.root.join("missing-history");
    fs::rename(&snapshots, &displaced).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert!(f.registry.join("beta").exists());
    assert!(f.backup(&sources[0]).is_dir());
    fs::rename(displaced, snapshots).unwrap();
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    f.assert_clean();
}

#[test]
fn delete_preserves_source_history_selection_when_the_replacement_creates_a_default() {
    let f = Fixture::new();
    let sources = f.sources();
    let legacy = f.home.join("history/.riela/workflow-history");
    fs::create_dir_all(&legacy).unwrap();
    fs::write(
        f.candidate.join("workflow.json"),
        br#"{"id":"replacement","loop":{"selfEvolution":{"historyRoot":".noko/workflow-history"}}}"#,
    )
    .unwrap();
    f.service().consolidate_delete(f.request(&sources)).unwrap();
    for name in SOURCES {
        assert_eq!(
            fs::read_dir(legacy.join(name).join("snapshots"))
                .unwrap()
                .count(),
            1
        );
    }
    assert!(
        f.home
            .join("history/.noko/workflow-history/replacement/snapshots")
            .is_dir()
    );
    f.assert_clean();
}

#[test]
fn delete_rejects_unavailable_before_history_before_publication() {
    let f = Fixture::new();
    fs::write(
        f.registry.join("alpha/workflow.json"),
        br#"{"id":"alpha","nodes":[],"sourcePath":"missing.json"}"#,
    )
    .unwrap();
    let sources = f.sources();
    let service = f.service();
    assert!(service.fetch(&sources[0]).is_ok());
    let result = service.consolidate_delete(f.request(&sources));
    assert!(
        matches!(result, Err(CatalogError::Mutable(MutableError::History(_)))),
        "{result:?}"
    );
    assert!(!f.registry.join("replacement").exists());
    assert!(f.registry.join("alpha/workflow.json").is_file());
    assert!(f.registry.join("beta/workflow.json").is_file());
    assert!(f.service().fetch(&query("beta")).is_ok());
    f.assert_clean();
}

fn remove_durable_selection(f: &Fixture) {
    // Retain predecessor field order so the authenticated record is canonical.
    let raw = fs::read_to_string(f.journal()).unwrap();
    let mut record = raw
        .strip_prefix("{\"record\":")
        .unwrap()
        .rsplit_once(",\"checksum\":")
        .unwrap()
        .0
        .to_owned();
    let start = record.find(",\"selected\":").unwrap();
    let value_start = start + ",\"selected\":".len();
    let value_end = record[value_start..].find(']').unwrap() + value_start + 1;
    let selection: Vec<String> = serde_json::from_str(&record[value_start..value_end]).unwrap();
    assert!(selection.iter().all(|relative| !relative.contains(']')));
    record.replace_range(start..value_end, "");
    let checksum = noko_registry::wfhistory::chunks::sha256(record.as_bytes());
    fs::write(
        f.journal(),
        format!(r#"{{"record":{record},"checksum":"{checksum}"}}"#),
    )
    .unwrap();
}

fn add_surviving_parent(f: &Fixture) -> PathBuf {
    let parent = f.registry.join("survivor");
    fs::create_dir(&parent).unwrap();
    let definition = parent.join("workflow.json");
    fs::write(&definition, br#"{"id":"survivor","nodes":[]}"#).unwrap();
    fs::write(
        f.candidate.join("workflow.json"),
        br#"{"id":"replacement","extends":"survivor"}"#,
    )
    .unwrap();
    definition
}

fn activate_history_defaults(f: &Fixture) -> PathBuf {
    let legacy = f.home.join("history/.riela/workflow-history");
    fs::create_dir_all(&legacy).unwrap();
    fs::write(
        f.candidate.join("workflow.json"),
        br#"{"id":"replacement","loop":{"selfEvolution":{"historyRoot":".noko/workflow-history"}}}"#,
    )
    .unwrap();
    legacy
}

fn assert_source_history_legacy(f: &Fixture, legacy: &Path) {
    for name in SOURCES {
        let anchor = f
            .registry
            .join(format!(".registry-state/history-root-{name}.json"));
        let anchor: serde_json::Value = serde_json::from_slice(&fs::read(anchor).unwrap()).unwrap();
        assert_eq!(anchor["relativeHistoryRoot"], ".riela/workflow-history");
        assert_eq!(
            fs::read_dir(legacy.join(name).join("snapshots"))
                .unwrap()
                .count(),
            1
        );
    }
    f.assert_clean();
}

#[test]
fn prepared_delete_checks_surviving_inheritance_before_publishing() {
    let f = Fixture::new();
    let parent = add_surviving_parent(&f);
    let sources = f.sources();
    let original = SOURCES.map(|name| inode(&f.registry.join(name)));
    let mut interrupted = false;
    let result = f
        .service()
        .consolidate_delete_with_hook(f.request(&sources), |event| {
            if event == Event::Phase(Phase::Prepared) {
                fs::rename(&parent, f.root.join("moved-parent.json")).unwrap();
                interrupted = true;
            }
            Ok(())
        });
    assert!(interrupted);
    assert!(matches!(
        result,
        Err(CatalogError::Mutable(MutableError::RecoveryRequired))
    ));
    assert!(!f.registry.join("replacement").exists());
    assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), original);
    assert!(f.service().fetch(&query("alpha")).is_ok());
    f.assert_clean();
}

#[test]
fn committed_predecessor_requires_surviving_inheritance_to_clean_up() {
    let f = Fixture::new();
    let parent = add_surviving_parent(&f);
    let valid_parent = fs::read(&parent).unwrap();
    let sources = f.sources();
    f.set_activation(origin(&sources[0]), "original reason");
    f.stop_at(f.request(&sources), Event::Phase(Phase::Committed));
    remove_durable_selection(&f);
    fs::write(&parent, br#"{"id":"survivor","extends":"alpha"}"#).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    let originals = sources.each_ref().map(|source| inode(&f.backup(source)));
    let activation = fs::read(f.home.join("workflow-state/activation.json")).unwrap();
    for _ in 0..2 {
        assert!(matches!(
            f.owner().open("replacement", &|_| true),
            Err(MutableError::RecoveryRequired)
        ));
        assert_eq!(fs::read(f.journal()).unwrap(), journal);
        assert_eq!(
            sources.each_ref().map(|source| inode(&f.backup(source))),
            originals
        );
        assert_eq!(
            fs::read(f.home.join("workflow-state/activation.json")).unwrap(),
            activation
        );
    }
    fs::write(parent, valid_parent).unwrap();
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    f.assert_clean();
}

#[test]
fn current_and_proven_legacy_replay_can_begin_source_capture() {
    for predecessor in [false, true] {
        let f = Fixture::new();
        let legacy = activate_history_defaults(&f);
        let sources = f.sources();
        f.stop_at(f.request(&sources), Event::Phase(Phase::RetiringSources));
        if predecessor {
            remove_durable_selection(&f);
        }
        assert!(f.owner().open("replacement", &|_| true).is_ok());
        assert_source_history_legacy(&f, &legacy);
    }
}

#[test]
fn predecessor_with_possible_default_redirection_preserves_evidence() {
    let f = Fixture::new();
    let legacy = activate_history_defaults(&f);
    let sources = f.sources();
    let original = SOURCES.map(|name| inode(&f.registry.join(name)));
    f.stop_at(f.request(&sources), Event::Phase(Phase::RetiringSources));
    remove_durable_selection(&f);
    // The predecessor created the directory before writing its first-writer anchor.
    let redirected = f.home.join("history/.noko/workflow-history/replacement");
    fs::create_dir_all(&redirected).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    for _ in 0..2 {
        assert!(matches!(
            f.owner().open("replacement", &|_| true),
            Err(MutableError::RecoveryRequired)
        ));
        assert_eq!(fs::read(f.journal()).unwrap(), journal);
        assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), original);
        assert_eq!(fs::read_dir(&redirected).unwrap().count(), 0);
        assert_eq!(fs::read_dir(&legacy).unwrap().count(), 0);
    }
    fs::remove_dir(redirected).unwrap();
    fs::remove_dir(f.home.join("history/.noko/workflow-history")).unwrap();
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    assert_source_history_legacy(&f, &legacy);
}

#[test]
fn interruption_between_source_captures_requires_a_proven_legacy_binding() {
    for predecessor in [false, true] {
        let f = Fixture::new();
        let legacy = activate_history_defaults(&f);
        let sources = f.sources();
        let originals = SOURCES.map(|name| inode(&f.registry.join(name)));
        let beta_history = legacy.join("beta");
        let blocked_path = beta_history.join("snapshots");
        let result = f
            .service()
            .consolidate_delete_with_hook(f.request(&sources), |event| {
                if event == Event::Phase(Phase::RetiringSources) {
                    fs::create_dir(&beta_history).unwrap();
                    fs::write(&blocked_path, b"capture interruption").unwrap();
                }
                Ok(())
            });
        assert!(matches!(
            result,
            Err(CatalogError::Mutable(MutableError::History(_)))
        ));
        let alpha_snapshots = legacy.join("alpha/snapshots");
        assert_eq!(fs::read_dir(&alpha_snapshots).unwrap().count(), 1);
        fs::remove_file(blocked_path).unwrap();
        if predecessor {
            remove_durable_selection(&f);
            let beta_anchor = f.registry.join(".registry-state/history-root-beta.json");
            let saved_anchor = f.root.join("saved-beta-anchor.json");
            fs::rename(&beta_anchor, &saved_anchor).unwrap();
            let journal = fs::read(f.journal()).unwrap();
            for _ in 0..2 {
                assert!(matches!(
                    f.owner().open("replacement", &|_| true),
                    Err(MutableError::RecoveryRequired)
                ));
                assert_eq!(fs::read(f.journal()).unwrap(), journal);
                assert_eq!(SOURCES.map(|name| inode(&f.registry.join(name))), originals);
                assert_eq!(fs::read_dir(&alpha_snapshots).unwrap().count(), 1);
                assert!(!beta_anchor.exists());
                assert!(fs::read_dir(&beta_history).unwrap().next().is_none());
            }
            fs::rename(saved_anchor, beta_anchor).unwrap();
        }
        assert!(f.owner().open("replacement", &|_| true).is_ok());
        assert_source_history_legacy(&f, &legacy);
    }
}

#[test]
fn committed_delete_requires_the_exact_replacement_after_snapshot() {
    for corrupt_chunk in [false, true] {
        let f = Fixture::new();
        let sources = f.sources();
        f.set_activation("unrelated", "preserve exact bytes");
        f.stop_at(f.request(&sources), Event::Phase(Phase::Committed));
        let journal = fs::read(f.journal()).unwrap();
        let backups = sources.each_ref().map(|source| inode(&f.backup(source)));
        let activation = fs::read(f.home.join("workflow-state/activation.json")).unwrap();
        let history = f.home.join("history/.noko/workflow-history/replacement");
        let snapshots = history.join("snapshots");
        let snapshot = fs::read_dir(&snapshots)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        assert!(
            snapshot
                .file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("registry-after-")
        );
        let displaced = snapshots.join("displaced");
        let hash = noko_registry::wfhistory::chunks::sha256(REPLACEMENT);
        let chunk = history.join(format!("chunks/sha256/{}/{hash}/data", &hash[..2]));
        let originals = fs::read(&chunk).unwrap();
        let set_chunk = |bytes: &[u8]| {
            fs::set_permissions(&chunk, fs::Permissions::from_mode(0o600)).unwrap();
            fs::write(&chunk, bytes).unwrap();
            fs::set_permissions(&chunk, fs::Permissions::from_mode(0o444)).unwrap();
        };
        if corrupt_chunk {
            set_chunk(b"bad after-history fixture bytes");
        } else {
            fs::rename(&snapshot, &displaced).unwrap();
        }
        for _ in 0..2 {
            assert!(matches!(
                f.owner().open("replacement", &|_| true),
                Err(MutableError::RecoveryRequired)
            ));
            assert_eq!(fs::read(f.journal()).unwrap(), journal);
            assert_eq!(
                sources.each_ref().map(|source| inode(&f.backup(source))),
                backups
            );
            assert_eq!(
                fs::read(f.home.join("workflow-state/activation.json")).unwrap(),
                activation
            );
        }
        if corrupt_chunk {
            set_chunk(&originals);
        } else {
            fs::rename(displaced, snapshot).unwrap();
        }
        assert!(f.owner().open("replacement", &|_| true).is_ok());
        f.assert_clean();
    }
}
