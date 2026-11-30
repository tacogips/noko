#![cfg(unix)]

use noko_flock::LockRegistry;
use noko_registry::{
    activation::{ActivationError, ActivationRecord, ActivationStore, OriginId},
    catalog::{Catalog, CatalogError, CatalogScope, DirectSource, WorkflowQuery, WorkflowScope},
    coordinator::consolidate::{ConsolidationPhase as Phase, DeactivateConsolidation},
    mutable::{MutableError, MutableRegistry},
    reglock::Held,
    service::RegistryService,
    wfhistory::{
        identity::{BundleIdentity, HistoryScope, HistorySourceKind},
        snapshots::SnapshotStore,
    },
};
use std::{
    fs,
    io::ErrorKind,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
};

const REPLACEMENT: &[u8] =
    b"{\"id\":\"replacement\",\"nodes\":[{\"id\":\"run\",\"kind\":\"agent\"}]}";
const PHASES: [Phase; 4] = [
    Phase::Prepared,
    Phase::ReplacementPublished,
    Phase::RetiringSources,
    Phase::Committed,
];

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
    project: PathBuf,
    home: PathBuf,
    registry: PathBuf,
    candidate: PathBuf,
    direct: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let project = root.join("project");
        let home = root.join("home");
        let registry = home.join("temporary-workflows");
        let candidate = root.join("candidate");
        let direct = root.join("direct");
        let f = Self {
            _temp: temp,
            root,
            project,
            home,
            registry,
            candidate,
            direct,
        };
        let authored = f.project.join(".noko/workflows/alpha");
        for dir in [
            authored.clone(),
            f.direct.clone(),
            f.candidate.clone(),
            f.home.join("history"),
            f.registry.join(".registry-state/locks"),
            f.registry.join(".registry-state/transactions"),
        ] {
            fs::create_dir_all(dir).unwrap();
        }
        for dir in [".registry-state", ".registry-state/transactions"] {
            fs::set_permissions(f.registry.join(dir), fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::write(
            authored.join("workflow.json"),
            br#"{"id":"alpha","nodes":[]}"#,
        )
        .unwrap();
        fs::write(
            f.direct.join("workflow.json"),
            br#"{"id":"beta","nodes":[]}"#,
        )
        .unwrap();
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
            Catalog::new(self.project.clone(), self.home.clone(), self.owner())
                .with_direct_sources(vec![DirectSource {
                    scope: CatalogScope::User,
                    name: "beta".into(),
                    directory: self.direct.clone(),
                }]),
        )
    }

    fn query(name: &str) -> WorkflowQuery {
        WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: name.into(),
            origin_id: None,
            include_deactivated: true,
        }
    }

    fn sources(&self) -> [WorkflowQuery; 2] {
        let service = self.service();
        ["alpha", "beta"].map(|name| {
            let mut query = Self::query(name);
            query.origin_id = Some(service.resolve(&query).unwrap().candidate.origin_id);
            query
        })
    }

    fn request<'a>(&'a self, sources: &'a [WorkflowQuery]) -> DeactivateConsolidation<'a> {
        DeactivateConsolidation {
            sources,
            replacement_id: "replacement",
            replacement: &self.candidate,
            replacement_activation: None,
            source_deactivation: record("consolidated"),
        }
    }

    fn journal(&self) -> PathBuf {
        self.registry
            .join(".registry-state/consolidation/pending.json")
    }

    fn activation_path(&self) -> PathBuf {
        self.home.join("workflow-state/activation.json")
    }

    fn record(&self, origin: &str) -> Option<ActivationRecord> {
        let activation = ActivationStore::new(self.home.join("workflow-state"));
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
            .unwrap();
        activation.record(&held, &OriginId(origin.into())).unwrap()
    }

    fn set(&self, origin: &str, value: Option<ActivationRecord>) {
        let dir = self.home.join("workflow-state");
        if !dir.exists() {
            fs::create_dir(&dir).unwrap();
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let activation = ActivationStore::new(dir);
        let mut held = Held::new();
        held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
            .unwrap();
        activation
            .set(&held, OriginId(origin.into()), value)
            .unwrap();
    }

    fn assert_clean(&self) {
        assert!(!self.journal().exists());
        for dir in ["staging", "retirement"] {
            let path = self.journal().with_file_name(dir);
            assert_eq!(fs::read_dir(path).unwrap().count(), 0);
        }
    }

    fn assert_activation(&self, sources: &[WorkflowQuery], reason: Option<&str>) {
        for source in sources {
            assert_eq!(
                self.record(source.origin_id.as_deref().unwrap()),
                reason.map(record)
            );
        }
    }

    fn stop_at(&self, sources: &[WorkflowQuery], phase: Phase) {
        self.stop_request_at(self.request(sources), phase);
    }

    fn stop_request_at(&self, request: DeactivateConsolidation<'_>, phase: Phase) {
        let mut reached = false;
        let result = self.service().consolidate_with_hook(request, |current| {
            if current == phase {
                reached = true;
                return Err(MutableError::WouldBlock);
            }
            Ok(())
        });
        assert!(reached, "did not reach {phase:?}: {result:?}");
        assert!(matches!(
            result,
            Err(CatalogError::Mutable(MutableError::WouldBlock))
        ));
        assert!(self.journal().exists());
    }
}

fn record(reason: &str) -> ActivationRecord {
    ActivationRecord {
        reason: reason.into(),
    }
}

#[test]
fn public_consolidation_publishes_and_retires_only_the_exact_origins() {
    let f = Fixture::new();
    let sources = f.sources();
    let shadow = f.home.join("workflows/alpha");
    fs::create_dir_all(&shadow).unwrap();
    fs::write(
        shadow.join("workflow.json"),
        br#"{"id":"alpha","nodes":[]}"#,
    )
    .unwrap();
    let service = f.service();
    let mut request = f.request(&sources);
    request.replacement_activation = Some(record("manual hold"));
    let replacement = service.consolidate(request).unwrap();
    assert_eq!(replacement.workflow_id.as_str(), "replacement");
    assert_eq!(replacement.definition_revision.len(), 64);
    assert_eq!(
        service.fetch(&Fixture::query("replacement")).unwrap().1,
        REPLACEMENT
    );
    assert_eq!(
        f.record(&replacement.origin_id),
        Some(record("manual hold"))
    );
    f.assert_activation(&sources, Some("consolidated"));
    assert!(f.direct.join("workflow.json").exists());
    let snapshots = f
        .home
        .join("history/.noko/workflow-history/replacement/snapshots");
    let snapshots = fs::read_dir(snapshots)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(snapshots.len(), 1);
    assert!(snapshots[0].starts_with("registry-after-"));
    let mut query = Fixture::query("alpha");
    query.scope = WorkflowScope::User;
    assert!(service.resolve(&query).unwrap().candidate.active);
    f.assert_clean();
}

#[test]
fn ordinary_mutable_read_replays_each_durable_consolidation_phase() {
    for phase in PHASES {
        let f = Fixture::new();
        let sources = f.sources();
        f.stop_at(&sources, phase);
        let reopened = f.owner().open("replacement", &|_| true);
        if phase == Phase::Prepared {
            assert!(reopened.is_err());
            assert!(!f.registry.join("replacement").exists());
            f.assert_activation(&sources, None);
        } else {
            let bundle = reopened.unwrap();
            assert_eq!(bundle.definition_revision.len(), 64);
            f.assert_activation(&sources, Some("consolidated"));
        }
        f.assert_clean();
    }
}

#[test]
fn later_missing_replacement_restores_exact_prior_activations() {
    let f = Fixture::new();
    let sources = f.sources();
    let alpha = sources[0].origin_id.as_deref().unwrap();
    let beta = sources[1].origin_id.as_deref().unwrap();
    f.set(alpha, Some(record("original alpha reason")));
    f.stop_at(&sources, Phase::RetiringSources);
    f.set(alpha, Some(record("consolidated")));
    fs::rename(f.registry.join("replacement"), f.root.join("missing")).unwrap();
    assert!(f.service().resolve(&Fixture::query("alpha")).is_ok());
    assert_eq!(f.record(alpha), Some(record("original alpha reason")));
    assert_eq!(f.record(beta), None);
    f.assert_clean();
}

#[test]
fn wrong_replacement_digest_keeps_files_activations_and_journal_unchanged() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(&sources, Phase::ReplacementPublished);
    let workflow = f.registry.join("replacement/workflow.json");
    fs::write(&workflow, br#"{"id":"replacement","nodes":[]}"#).unwrap();
    let before = fs::read(f.journal()).unwrap();
    let activation_before = fs::read(f.home.join("workflow-state/activation.json")).ok();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(f.journal()).unwrap(), before);
    assert_eq!(
        fs::read(&workflow).unwrap(),
        br#"{"id":"replacement","nodes":[]}"#
    );
    assert_eq!(
        fs::read(f.home.join("workflow-state/activation.json")).ok(),
        activation_before
    );
}

#[test]
fn catalog_reader_cannot_observe_uncommitted_publication() {
    let f = Fixture::new();
    let sources = f.sources();
    let mut observed = false;
    f.service()
        .consolidate_with_hook(f.request(&sources), |phase| {
            if phase == Phase::ReplacementPublished {
                assert!(f.registry.join("replacement").exists());
                assert!(matches!(
                    f.service().resolve(&Fixture::query("replacement")),
                    Err(CatalogError::Mutable(MutableError::WouldBlock))
                ));
                observed = true;
            }
            Ok(())
        })
        .unwrap();
    assert!(observed);
    assert!(f.service().resolve(&Fixture::query("replacement")).is_ok());
    f.assert_clean();
}

#[test]
fn duplicate_origin_and_replacement_collision_never_publish() {
    let f = Fixture::new();
    let sources = f.sources();
    let duplicates = [sources[0].clone(), sources[0].clone()];
    assert!(f.service().consolidate(f.request(&duplicates)).is_err());
    assert!(!f.journal().exists());

    let mut request = f.request(&sources);
    request.replacement_id = "alpha";
    assert!(matches!(
        f.service().consolidate(request),
        Err(CatalogError::DuplicateWorkflow)
    ));
    assert!(!f.journal().exists());
    f.assert_activation(&sources, None);
}

#[test]
fn source_drift_stops_replay_before_it_restores_or_retires_any_origin() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(&sources, Phase::RetiringSources);
    f.set(
        sources[0].origin_id.as_deref().unwrap(),
        Some(record("consolidated")),
    );
    let activation = f.home.join("workflow-state/activation.json");
    let before = fs::read(&activation).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    let source = f.direct.join("workflow.json");
    fs::write(
        &source,
        br#"{"id":"beta","nodes":[{"id":"run","kind":"agent"}]}"#,
    )
    .unwrap();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert_eq!(fs::read(activation).unwrap(), before);
    assert!(f.registry.join("replacement").exists());
}

#[test]
fn pending_recovery_never_recreates_a_missing_origin_lock() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(&sources, Phase::ReplacementPublished);
    let locks = f.registry.join(".registry-state/locks");
    let origin = sources[0].origin_id.as_ref().unwrap();
    let digest = ring::digest::digest(&ring::digest::SHA256, origin.as_bytes());
    let name: String = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let lock = locks.join(format!("{name}.lock"));
    fs::remove_file(&lock).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert!(!lock.exists());
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    f.assert_activation(&sources, None);
}

#[test]
fn prepared_record_recovers_after_the_replacement_rename() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(&sources, Phase::Prepared);
    let staging = f.journal().with_file_name("staging");
    let mut stage = fs::read_dir(staging).unwrap();
    let candidate = stage.next().unwrap().unwrap().path();
    assert!(stage.next().is_none());
    fs::rename(candidate, f.registry.join("replacement")).unwrap();
    let mut query = Fixture::query("replacement");
    query.include_deactivated = false;
    assert_eq!(f.service().fetch(&query).unwrap().1, REPLACEMENT);
    f.assert_activation(&sources, Some("consolidated"));
    f.assert_clean();
}

#[test]
fn aggregate_activation_size_is_checked_before_publication_and_at_the_reader_bound() {
    const LIMIT: usize = 1024 * 1024;
    let f = Fixture::new();
    let sources = f.sources();
    f.set("unrelated", Some(record("keep")));
    let prior = fs::read(f.activation_path()).unwrap();

    let mut oversized = f.request(&sources);
    oversized.source_deactivation = record(&"x".repeat(530_000));
    assert!(matches!(
        f.service().consolidate(oversized),
        Err(CatalogError::Activation(ActivationError::StateTooLarge))
    ));
    assert!(!f.registry.join("replacement").exists());
    assert!(!f.journal().exists());
    assert_eq!(fs::read(f.activation_path()).unwrap(), prior);
    assert!(f.service().resolve(&Fixture::query("alpha")).is_ok());

    let mut state: serde_json::Value = serde_json::from_slice(&prior).unwrap();
    for source in &sources {
        state["deactivated"][source.origin_id.as_deref().unwrap()] =
            serde_json::to_value(record("")).unwrap();
    }
    let overhead = serde_json::to_vec(&state).unwrap().len();
    let reason = "x".repeat((LIMIT - overhead) / sources.len());
    let mut fits = f.request(&sources);
    fits.source_deactivation = record(&reason);
    f.service().consolidate(fits).unwrap();
    let len = fs::metadata(f.activation_path()).unwrap().len() as usize;
    assert!((LIMIT - 1..=LIMIT).contains(&len));
    assert!(f.service().fetch(&Fixture::query("replacement")).is_ok());
    f.assert_activation(&sources, Some(&reason));
    assert_eq!(f.record("unrelated"), Some(record("keep")));
    f.assert_clean();
}

#[test]
fn activation_writer_preserves_the_existing_map_on_overflow() {
    let f = Fixture::new();
    f.set("keep", Some(record("original")));
    let before = fs::read(f.activation_path()).unwrap();
    let activation = ActivationStore::new(f.home.join("workflow-state"));
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
        .unwrap();
    assert!(matches!(
        activation.set(
            &held,
            OriginId("overflow".into()),
            Some(record(&"x".repeat(1024 * 1024))),
        ),
        Err(ActivationError::StateTooLarge)
    ));
    assert_eq!(fs::read(f.activation_path()).unwrap(), before);
}

#[test]
fn replay_does_not_write_an_oversize_activation_state() {
    let f = Fixture::new();
    let sources = f.sources();
    let mut request = f.request(&sources);
    let reason = "x".repeat(450_000);
    request.source_deactivation = record(&reason);
    f.stop_request_at(request, Phase::ReplacementPublished);
    f.set("unrelated", Some(record(&"y".repeat(200_000))));
    let activation = fs::read(f.activation_path()).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(f.activation_path()).unwrap(), activation);
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert_eq!(
        fs::read(f.registry.join("replacement/workflow.json")).unwrap(),
        REPLACEMENT
    );
    f.set("unrelated", None);
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    f.assert_activation(&sources, Some(&reason));
    f.assert_clean();
}

#[test]
fn pending_recovery_requires_the_original_catalog_guard() {
    for use_catalog in [false, true] {
        for replaced in [false, true] {
            let f = Fixture::new();
            let sources = f.sources();
            f.set("unrelated", Some(record("keep")));
            f.stop_at(&sources, Phase::ReplacementPublished);
            let lock = f.registry.join(".registry-state/catalog.lock");
            let original = f.root.join("original-catalog.lock");
            fs::rename(&lock, &original).unwrap();
            if replaced {
                fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&lock)
                    .unwrap();
            }
            let activation = fs::read(f.activation_path()).unwrap();
            let journal = fs::read(f.journal()).unwrap();
            if use_catalog {
                assert!(matches!(
                    f.service().fetch(&Fixture::query("replacement")),
                    Err(CatalogError::Mutable(MutableError::RecoveryRequired))
                ));
            } else {
                assert!(matches!(
                    f.owner().open("replacement", &|_| true),
                    Err(MutableError::RecoveryRequired)
                ));
            }
            assert_eq!(lock.exists(), replaced);
            assert_eq!(fs::read(f.activation_path()).unwrap(), activation);
            assert_eq!(fs::read(f.journal()).unwrap(), journal);
            assert_eq!(
                fs::read(f.registry.join("replacement/workflow.json")).unwrap(),
                REPLACEMENT
            );
            fs::rename(&original, &lock).unwrap();
            assert!(f.owner().open("replacement", &|_| true).is_ok());
            f.assert_clean();
        }
    }
}

#[test]
fn sibling_retirement_preflight_rejects_unowned_artifacts_before_outer_replay() {
    let f = Fixture::new();
    let sources = f.sources();
    f.stop_at(&sources, Phase::ReplacementPublished);
    let sibling = f.registry.join(".registry-state/retirement/unexplained");
    fs::create_dir(&sibling).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    let activation = fs::read(f.activation_path()).map_err(|error| error.kind());
    for _ in 0..2 {
        assert!(matches!(
            f.owner().open("replacement", &|_| true),
            Err(MutableError::RecoveryRequired)
        ));
        assert!(sibling.is_dir());
        assert_eq!(fs::read(f.journal()).unwrap(), journal);
        assert_eq!(
            fs::read(f.activation_path()).map_err(|error| error.kind()),
            activation
        );
        assert_eq!(
            fs::read(f.registry.join("replacement/workflow.json")).unwrap(),
            REPLACEMENT
        );
    }
    fs::remove_dir(sibling).unwrap();
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    f.assert_clean();
}

#[test]
fn staged_replacement_validates_its_history_destination_before_publication() {
    let f = Fixture::new();
    let sources = f.sources();
    let workflow = f.candidate.join("workflow.json");
    let definition = |history_root: &str| {
        serde_json::to_vec(&serde_json::json!({
            "id": "replacement",
            "nodes": [{"id": "run", "kind": "agent"}],
            "loop": {"selfEvolution": {"historyRoot": history_root}}
        }))
        .unwrap()
    };
    fs::write(&workflow, definition(".")).unwrap();
    assert!(matches!(
        f.service().consolidate(f.request(&sources)),
        Err(CatalogError::Mutable(MutableError::History(_)))
    ));
    assert!(!f.registry.join("replacement").exists());
    assert!(!f.journal().exists());
    assert!(f.service().fetch(&Fixture::query("alpha")).is_ok());

    let valid = definition("custom-history");
    fs::write(workflow, &valid).unwrap();
    f.service().consolidate(f.request(&sources)).unwrap();
    let home = f.home.join("history");
    let history = home.join("custom-history/replacement");
    let ownership = f.registry.join("replacement");
    let mut snapshots = fs::read_dir(history.join("snapshots")).unwrap();
    let id = snapshots.next().unwrap().unwrap().file_name();
    assert!(snapshots.next().is_none());
    let owner = ownership.to_str().unwrap();
    let target = BundleIdentity {
        workflow_id: "replacement".into(),
        source_scope: HistoryScope::User,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: owner.into(),
        ownership_root: owner.into(),
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: true,
    };
    let (_, files) = SnapshotStore::open(&home, &history, &ownership)
        .unwrap()
        .read_bundle(id.to_str().unwrap(), &target)
        .unwrap();
    assert_eq!(
        files
            .iter()
            .find(|file| file.metadata.relative_path == "workflow.json")
            .unwrap()
            .bytes,
        valid
    );
    f.assert_clean();
}

#[test]
fn source_root_permission_drift_stops_recovery_until_exact_permissions_return() {
    let f = Fixture::new();
    let sources = f.sources();
    fs::set_permissions(&f.direct, fs::Permissions::from_mode(0o755)).unwrap();
    f.stop_at(&sources, Phase::ReplacementPublished);
    let journal = fs::read(f.journal()).unwrap();
    fs::set_permissions(&f.direct, fs::Permissions::from_mode(0o775)).unwrap();
    assert!(matches!(
        f.owner().open("replacement", &|_| true),
        Err(MutableError::RecoveryRequired)
    ));
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert_eq!(
        fs::read(f.activation_path()).unwrap_err().kind(),
        ErrorKind::NotFound
    );
    assert_eq!(
        fs::read(f.registry.join("replacement/workflow.json")).unwrap(),
        REPLACEMENT
    );
    fs::set_permissions(&f.direct, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    f.assert_activation(&sources, Some("consolidated"));
    f.assert_clean();
}

#[test]
fn staged_replacement_rejects_existing_nondirectory_snapshot_storage() {
    for path in ["snapshots", "chunks/sha256"] {
        let f = Fixture::new();
        let sources = f.sources();
        let storage = f.home.join("history/.noko/workflow-history/replacement");
        let blocked = storage.join(path);
        fs::create_dir_all(blocked.parent().unwrap()).unwrap();
        fs::write(&blocked, b"preserve").unwrap();

        assert!(matches!(
            f.service().consolidate(f.request(&sources)),
            Err(CatalogError::Mutable(MutableError::History(_)))
        ));
        assert!(!f.registry.join("replacement").exists());
        assert_eq!(fs::read(blocked).unwrap(), b"preserve");
        assert!(f.service().fetch(&Fixture::query("alpha")).is_ok());
        f.assert_activation(&sources, None);
        f.assert_clean();
    }
}

#[test]
fn staged_replacement_rejects_unsafe_existing_snapshot_storage_modes() {
    let hash = noko_registry::wfhistory::chunks::sha256(REPLACEMENT);
    let shard = format!("chunks/sha256/{}", &hash[..2]);
    for (path, mode) in [("snapshots", 0o755), ("chunks", 0o775), (&shard, 0o755)] {
        let f = Fixture::new();
        let sources = f.sources();
        let storage = f.home.join("history/.noko/workflow-history/replacement");
        let blocked = storage.join(path);
        fs::create_dir_all(&blocked).unwrap();
        fs::set_permissions(&blocked, fs::Permissions::from_mode(mode)).unwrap();

        assert!(matches!(
            f.service().consolidate(f.request(&sources)),
            Err(CatalogError::Mutable(MutableError::History(_)))
        ));
        assert!(!f.registry.join("replacement").exists());
        assert_eq!(
            fs::metadata(&blocked).unwrap().permissions().mode() & 0o7777,
            mode
        );
        assert_eq!(fs::read_dir(&blocked).unwrap().count(), 0);
        assert!(f.service().fetch(&Fixture::query("alpha")).is_ok());
        f.assert_activation(&sources, None);
        f.assert_clean();

        fs::set_permissions(&blocked, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(f.service().consolidate(f.request(&sources)).is_ok());
        assert!(f.service().fetch(&Fixture::query("replacement")).is_ok());
        f.assert_clean();
    }
}

#[test]
fn staged_shared_node_replacement_uses_registry_siblings_with_existing_chunks() {
    let f = Fixture::new();
    let adjacent = f.registry.join("adjacent");
    fs::create_dir(&adjacent).unwrap();
    fs::write(
        adjacent.join("workflow.json"),
        br#"{"id":"adjacent","nodeRegistry":[{"id":"base","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    let shared_node = br#"{"nodeType":"agent"}"#;
    fs::write(adjacent.join("node.json"), shared_node).unwrap();
    let replacement =
        br#"{"id":"replacement","nodeRegistry":[{"id":"local","nodeRef":{"workflowId":"adjacent","nodeId":"base"}}]}"#;
    fs::write(f.candidate.join("workflow.json"), replacement).unwrap();

    let home = f.home.join("history");
    let history = home.join(".noko/workflow-history/replacement");
    fs::create_dir_all(&history).unwrap();
    SnapshotStore::open(&home, &history, &f.candidate)
        .unwrap()
        .publish("existing", "fixture", "node", shared_node)
        .unwrap();

    let sources = f.sources();
    let service = f.service();
    let hash = noko_registry::wfhistory::chunks::sha256(shared_node);
    let chunk = history.join(format!("chunks/sha256/{}/{hash}/data", &hash[..2]));
    let write_chunk = |bytes: &[u8]| {
        fs::set_permissions(&chunk, fs::Permissions::from_mode(0o600)).unwrap();
        fs::write(&chunk, bytes).unwrap();
        fs::set_permissions(&chunk, fs::Permissions::from_mode(0o444)).unwrap();
    };
    write_chunk(b"corrupt fixture");
    assert!(matches!(
        service.consolidate(f.request(&sources)),
        Err(CatalogError::Mutable(MutableError::History(_)))
    ));
    assert!(!f.registry.join("replacement").exists());
    assert_eq!(fs::read(&chunk).unwrap(), b"corrupt fixture");
    f.assert_clean();

    write_chunk(shared_node);
    service.consolidate(f.request(&sources)).unwrap();
    assert_eq!(
        service.fetch(&Fixture::query("replacement")).unwrap().1,
        replacement
    );
    assert_eq!(fs::read(adjacent.join("node.json")).unwrap(), shared_node);
    let snapshot = fs::read_dir(history.join("snapshots"))
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .find(|id| id.starts_with("registry-after-"))
        .unwrap();
    let ownership = f.registry.join("replacement");
    let store = SnapshotStore::open(&home, &history, &ownership).unwrap();
    let target: BundleIdentity = serde_json::from_value(
        serde_json::from_slice::<serde_json::Value>(
            &fs::read(
                history
                    .join("snapshots")
                    .join(&snapshot)
                    .join("manifest.json"),
            )
            .unwrap(),
        )
        .unwrap()["target"]
            .clone(),
    )
    .unwrap();
    assert_eq!(target.ownership_root, ownership.to_str().unwrap());
    let (_, files) = store.read_bundle(&snapshot, &target).unwrap();
    assert!(files.iter().any(|file| {
        file.metadata.relative_path == ".noko-shared-nodes/adjacent/node.json"
            && file.bytes == shared_node
    }));
    f.assert_activation(&sources, Some("consolidated"));
    f.assert_clean();
}

#[test]
fn replacement_history_cannot_overlap_an_admitted_source() {
    for first_writer in [false, true] {
        let mut f = Fixture::new();
        let home = f.home.join("history");
        let direct = home.join("beta");
        fs::rename(&f.direct, &direct).unwrap();
        f.direct = direct;
        let sources = f.sources();
        let source_workflow = f.direct.join("workflow.json");
        let source_before = fs::read(&source_workflow).unwrap();
        let beta = sources[1].origin_id.as_deref().unwrap();
        f.set(beta, Some(record("keep exact reason")));
        let activation_before = fs::read(f.activation_path()).unwrap();
        let configure_history = |root: &str| {
            let definition = serde_json::json!({
                "id": "replacement",
                "nodes": [{"id": "run", "kind": "agent"}],
                "loop": {"selfEvolution": {"historyRoot": root}}
            });
            fs::write(
                f.candidate.join("workflow.json"),
                serde_json::to_vec(&definition).unwrap(),
            )
            .unwrap();
        };
        let anchor = f
            .registry
            .join(".registry-state/history-root-replacement.json");
        let anchor_bytes = |relative: &str| {
            let owner = f.registry.join("replacement");
            format!(
                r#"{{"schemaVersion":1,"workflowId":"replacement","ownershipRoot":{},"relativeHistoryRoot":{}}}"#,
                serde_json::to_string(&owner).unwrap(),
                serde_json::to_string(relative).unwrap(),
            )
        };
        if first_writer {
            configure_history("disjoint");
            fs::write(&anchor, anchor_bytes("beta/history")).unwrap();
            fs::set_permissions(&anchor, fs::Permissions::from_mode(0o600)).unwrap();
        } else {
            configure_history("beta/history");
        }

        assert!(matches!(
            f.service().consolidate(f.request(&sources)),
            Err(CatalogError::Mutable(MutableError::History(_)))
        ));
        assert!(!f.registry.join("replacement").exists());
        assert!(!f.direct.join("history").exists());
        assert_eq!(fs::read(&source_workflow).unwrap(), source_before);
        assert_eq!(fs::read(f.activation_path()).unwrap(), activation_before);
        assert!(f.service().fetch(&Fixture::query("beta")).is_ok());
        f.assert_clean();
        if first_writer {
            assert_eq!(
                fs::read_to_string(&anchor).unwrap(),
                anchor_bytes("beta/history")
            );
            fs::write(&anchor, anchor_bytes("disjoint")).unwrap();
            // The existing disjoint location takes precedence over the request.
            configure_history("beta/history");
        } else {
            configure_history("disjoint");
        }
        f.service().consolidate(f.request(&sources)).unwrap();
        assert!(home.join("disjoint/replacement/snapshots").is_dir());
        assert!(!f.direct.join("history").exists());
        f.assert_clean();
    }
}

#[test]
fn consolidation_reserves_journal_capacity_for_publication_and_recovery() {
    const LIMIT: usize = 1024 * 1024;
    let f = Fixture::new();
    let sources = f.sources();
    let alpha = sources[0].origin_id.as_deref().unwrap();
    f.set(alpha, Some(record("")));
    f.stop_at(&sources, Phase::Prepared);
    let envelope = fs::read(f.journal()).unwrap();
    let prepared_size = envelope.len();
    let published_size = prepared_size + "\"ReplacementPublished\"".len() - "\"Prepared\"".len();
    // An ASCII reason adds exactly one byte per character to either envelope.
    let oversized_reason = "x".repeat(LIMIT - prepared_size - 6);
    assert_eq!(prepared_size + oversized_reason.len(), LIMIT - 6);
    assert!(published_size + oversized_reason.len() > LIMIT);
    assert!(f.service().fetch(&Fixture::query("alpha")).is_ok());
    f.assert_clean();

    f.set(alpha, Some(record(&oversized_reason)));
    let before = fs::read(f.activation_path()).unwrap();
    assert!(matches!(
        f.service().consolidate(f.request(&sources)),
        Err(CatalogError::Mutable(MutableError::Invalid))
    ));
    assert!(!f.registry.join("replacement").exists());
    assert_eq!(fs::read(f.activation_path()).unwrap(), before);
    assert!(f.service().fetch(&Fixture::query("alpha")).is_ok());
    f.assert_clean();

    let component = "a".repeat(100);
    let history_root = [component.as_str(); 6].join("/");
    let history_reason = &oversized_reason[..oversized_reason.len() - 400];
    assert!(published_size + history_reason.len() < LIMIT);
    assert!(prepared_size + history_reason.len() + history_root.len() > LIMIT);
    let candidate = f.candidate.join("workflow.json");
    fs::write(
        &candidate,
        serde_json::to_vec(&serde_json::json!({
            "id": "replacement",
            "nodes": [{"id": "run", "kind": "agent"}],
            "loop": {"selfEvolution": {"historyRoot": history_root}}
        }))
        .unwrap(),
    )
    .unwrap();
    f.set(alpha, Some(record(history_reason)));
    let before = fs::read(f.activation_path()).unwrap();
    assert!(matches!(
        f.service().consolidate(f.request(&sources)),
        Err(CatalogError::Mutable(MutableError::Invalid))
    ));
    assert!(!f.registry.join("replacement").exists());
    assert!(!f.home.join("history").join(&history_root).exists());
    assert_eq!(fs::read(f.activation_path()).unwrap(), before);
    f.assert_clean();

    fs::write(candidate, REPLACEMENT).unwrap();
    f.set(
        alpha,
        Some(record(&oversized_reason[..oversized_reason.len() - 256])),
    );
    f.stop_at(&sources, Phase::ReplacementPublished);
    assert!(fs::metadata(f.journal()).unwrap().len() as usize > LIMIT - 300);
    assert!(f.owner().open("replacement", &|_| true).is_ok());
    f.assert_activation(&sources, Some("consolidated"));
    f.assert_clean();
}
