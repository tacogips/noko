#![cfg(unix)]

use noko_fsafe::{Identity, Root};
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    activation::{ActivationRecord, ActivationStore, OriginId},
    catalog::{
        Catalog, CatalogError, CatalogPackage, CatalogScope, CatalogSource, DirectSource,
        PackageReader, ResolveError, WorkflowQuery, WorkflowScope,
    },
    compact::closure_revision,
    coordinator::consolidate::{ConsolidationPhase, DeactivateConsolidation, DeleteConsolidation},
    mutable::{MutableError, MutableRegistry},
    service::RegistryService,
};
use std::{
    fs,
    io::ErrorKind,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::{Arc, Mutex},
};

const PACKAGE_NAME: &str = "published";
const PACKAGE_WORKFLOW: &[u8] = br#"{"id":"packaged","nodes":[]}"#;
const PEER_WORKFLOW: &[u8] = br#"{"id":"peer","nodes":[{"id":"run","kind":"agent"}]}"#;
const REPLACEMENT: &[u8] = br#"{"id":"replacement","nodes":[{"id":"run","kind":"agent"}]}"#;
const DEPENDENCY: &[u8] = b"original package support";

struct FixtureReader {
    lock: Mutex<()>,
    revision: String,
}

impl PackageReader for FixtureReader {
    fn read_verified(
        &self,
        _package: &CatalogPackage,
        _workflow_id: &str,
    ) -> Result<Vec<u8>, CatalogError> {
        panic!("definition-only fetch does not verify a consolidation source");
    }

    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        workflow_id: &str,
        visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        assert_eq!(package.manifest.name, PACKAGE_NAME);
        assert_eq!(workflow_id, "packaged");
        let _held = self.lock.lock().unwrap();
        let verify = || {
            let revision =
                closure_revision(&package.root).map_err(|_| CatalogError::InvalidSource)?;
            if revision != self.revision {
                return Err(CatalogError::Resolve(ResolveError::DigestMismatch));
            }
            Ok(())
        };
        verify()?;
        visit(&Root::open(&package.root, true, None)?)?;
        verify()
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    base: PathBuf,
    project: PathBuf,
    home: PathBuf,
    registry: PathBuf,
    installation: PathBuf,
    installation_identity: Identity,
    shadow: PathBuf,
    candidate: PathBuf,
    adapter: Arc<FixtureReader>,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let project = base.join("project");
        let home = base.join("home");
        let registry = home.join("temporary-workflows");
        let installation = base.join("installed");
        let shadow = base.join("shadow");
        let candidate = base.join("candidate");
        for directory in [
            project.clone(),
            home.join("history"),
            registry.join(".registry-state/locks"),
            registry.join(".registry-state/transactions"),
            registry.join("peer"),
            installation.join("workflows/main"),
            shadow.clone(),
            candidate.clone(),
        ] {
            fs::create_dir_all(directory).unwrap();
        }
        for directory in [".registry-state", ".registry-state/transactions"] {
            fs::set_permissions(registry.join(directory), fs::Permissions::from_mode(0o700))
                .unwrap();
        }
        fs::write(
            installation.join("workflows/main/workflow.json"),
            PACKAGE_WORKFLOW,
        )
        .unwrap();
        fs::write(installation.join("support.bin"), DEPENDENCY).unwrap();
        fs::write(shadow.join("workflow.json"), PACKAGE_WORKFLOW).unwrap();
        fs::write(registry.join("peer/workflow.json"), PEER_WORKFLOW).unwrap();
        fs::write(candidate.join("workflow.json"), REPLACEMENT).unwrap();
        let installation_identity = Root::open(&installation, true, None).unwrap().identity();
        let adapter = Arc::new(FixtureReader {
            lock: Mutex::new(()),
            revision: closure_revision(&installation).unwrap(),
        });
        Self {
            _temp: temp,
            base,
            project,
            home,
            registry,
            installation,
            installation_identity,
            shadow,
            candidate,
            adapter,
        }
    }

    fn service(&self, with_verifier: bool) -> RegistryService {
        let owner = MutableRegistry::with_history_home(
            self.registry.clone(),
            self.base.clone(),
            self.home.join("history"),
        );
        let mut catalog = Catalog::new(self.project.clone(), self.home.clone(), owner.clone())
            .with_packages(vec![CatalogPackage {
                scope: CatalogScope::Project,
                root: self.installation.clone(),
                manifest: PackageManifestView {
                    name: PACKAGE_NAME.into(),
                    version: "1".into(),
                    kind: PackageKind::Workflow,
                    workflows: vec![WorkflowEntry {
                        id: "packaged".into(),
                        path: PathBuf::from("workflows/main"),
                    }],
                    integrity: IntegrityStatus::Verified,
                    plugin_actions: vec![],
                },
            }])
            .with_direct_sources(vec![DirectSource {
                scope: CatalogScope::User,
                name: PACKAGE_NAME.into(),
                directory: self.shadow.clone(),
            }]);
        if with_verifier {
            catalog = catalog.with_package_reader(self.adapter.clone());
        }
        RegistryService::with_catalog(owner, catalog)
    }

    fn sources(&self, service: &RegistryService) -> [WorkflowQuery; 2] {
        let mut package = query(PACKAGE_NAME);
        let selected = service.resolve(&package).unwrap();
        assert_eq!(selected.source, CatalogSource::Package);
        package.origin_id = Some(selected.candidate.origin_id);
        let mut peer = query("peer");
        let selected = service.resolve(&peer).unwrap();
        assert_eq!(selected.source, CatalogSource::Mutable);
        peer.origin_id = Some(selected.candidate.origin_id);
        [package, peer]
    }

    fn deactivate<'a>(&'a self, sources: &'a [WorkflowQuery]) -> DeactivateConsolidation<'a> {
        DeactivateConsolidation {
            sources,
            replacement_id: "replacement",
            replacement: &self.candidate,
            replacement_activation: None,
            source_deactivation: ActivationRecord {
                reason: "consolidated".into(),
            },
        }
    }

    fn journal(&self) -> PathBuf {
        self.registry
            .join(".registry-state/consolidation/pending.json")
    }

    fn activation_bytes(&self) -> Option<Vec<u8>> {
        match fs::read(self.home.join("workflow-state/activation.json")) {
            Ok(bytes) => Some(bytes),
            Err(error) if error.kind() == ErrorKind::NotFound => None,
            Err(error) => panic!("could not read activation state: {error}"),
        }
    }

    fn assert_active(&self, sources: &[WorkflowQuery; 2], expected: bool) {
        let state = ActivationStore::new(self.home.join("workflow-state"));
        for source in sources {
            assert_eq!(
                state
                    .is_active(&OriginId(source.origin_id.clone().unwrap()))
                    .unwrap(),
                expected
            );
        }
    }

    fn assert_sources_unchanged(&self, dependency: &[u8]) {
        let installation = Root::open(&self.installation, true, None).unwrap();
        assert_eq!(installation.identity(), self.installation_identity);
        for (path, bytes) in [
            (
                self.installation.join("workflows/main/workflow.json"),
                PACKAGE_WORKFLOW,
            ),
            (self.installation.join("support.bin"), dependency),
            (self.registry.join("peer/workflow.json"), PEER_WORKFLOW),
            (self.shadow.join("workflow.json"), PACKAGE_WORKFLOW),
        ] {
            assert_eq!(fs::read(path).unwrap(), bytes);
        }
    }

    fn stop_after_publication(&self, sources: &[WorkflowQuery; 2]) {
        let mut reached_publication = false;
        let result = self
            .service(true)
            .consolidate_with_hook(self.deactivate(sources), |phase| {
                if phase == ConsolidationPhase::ReplacementPublished {
                    reached_publication = true;
                    return Err(MutableError::WouldBlock);
                }
                Ok(())
            });
        assert!(reached_publication, "did not reach publication: {result:?}");
        assert!(matches!(
            result,
            Err(CatalogError::Mutable(MutableError::WouldBlock))
        ));
        assert!(self.journal().is_file());
    }
}

fn query(name: &str) -> WorkflowQuery {
    WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: name.into(),
        origin_id: None,
        include_deactivated: false,
    }
}

fn assert_shadow_active(service: &RegistryService) {
    let mut shadow = query(PACKAGE_NAME);
    shadow.scope = WorkflowScope::User;
    let found = service.resolve(&shadow).unwrap();
    assert_eq!(found.source, CatalogSource::Direct);
    assert!(found.candidate.active);
}

#[test]
fn package_consolidation_deactivates_only_both_exact_sources_and_leaves_package_installed() {
    let fixture = Fixture::new();
    let service = fixture.service(true);
    let sources = fixture.sources(&service);

    let replacement = service.consolidate(fixture.deactivate(&sources)).unwrap();
    assert_eq!(replacement.workflow_id.as_str(), "replacement");
    assert_eq!(service.fetch(&query("replacement")).unwrap().1, REPLACEMENT);
    fixture.assert_active(&sources, false);
    fixture.assert_sources_unchanged(DEPENDENCY);
    assert_shadow_active(&service);
    assert!(!fixture.journal().exists());
}

#[test]
fn package_consolidation_replays_through_ordinary_catalog_without_verifier() {
    let fixture = Fixture::new();
    let sources = fixture.sources(&fixture.service(true));
    fixture.stop_after_publication(&sources);
    fixture.assert_active(&sources, true);

    let reopened = fixture.service(false);
    assert_eq!(
        reopened.fetch(&query("replacement")).unwrap().1,
        REPLACEMENT
    );
    fixture.assert_active(&sources, false);
    fixture.assert_sources_unchanged(DEPENDENCY);
    assert_shadow_active(&reopened);
    assert!(!fixture.journal().exists());
}

#[test]
fn package_consolidation_rejects_installation_drift_without_admitting_shadow() {
    let fixture = Fixture::new();
    let service = fixture.service(true);
    let sources = fixture.sources(&service);
    let mut unpinned = sources.clone();
    unpinned[0].origin_id = None;
    let changed = b"changed installation support";
    fs::write(fixture.installation.join("support.bin"), changed).unwrap();
    let activation = fixture.activation_bytes();

    assert!(matches!(
        service.consolidate(fixture.deactivate(&unpinned)),
        Err(CatalogError::Resolve(ResolveError::DigestMismatch))
    ));
    assert!(!fixture.journal().exists());
    assert!(!fixture.registry.join("replacement").exists());
    assert_eq!(fixture.activation_bytes(), activation);
    fixture.assert_active(&sources, true);
    fixture.assert_sources_unchanged(changed);
    assert_shadow_active(&service);
}

#[test]
fn package_consolidation_replay_rejects_drift_without_mutating_pending_state() {
    let fixture = Fixture::new();
    let sources = fixture.sources(&fixture.service(true));
    fixture.stop_after_publication(&sources);
    let journal = fs::read(fixture.journal()).unwrap();
    let activation = fixture.activation_bytes();
    let changed = b"changed installation support";
    fs::write(fixture.installation.join("support.bin"), changed).unwrap();

    let reopened = fixture.service(false);
    assert!(matches!(
        reopened.resolve(&query(PACKAGE_NAME)),
        Err(CatalogError::Mutable(MutableError::RecoveryRequired))
    ));
    assert_eq!(fs::read(fixture.journal()).unwrap(), journal);
    assert_eq!(fixture.activation_bytes(), activation);
    assert_eq!(
        fs::read(fixture.registry.join("replacement/workflow.json")).unwrap(),
        REPLACEMENT
    );
    fixture.assert_active(&sources, true);
    fixture.assert_sources_unchanged(changed);

    fs::write(fixture.installation.join("support.bin"), DEPENDENCY).unwrap();
    assert_eq!(
        reopened.fetch(&query("replacement")).unwrap().1,
        REPLACEMENT
    );
    fixture.assert_active(&sources, false);
    assert_shadow_active(&reopened);
    assert!(!fixture.journal().exists());
}

#[test]
fn package_consolidation_delete_rejects_package_before_prepared() {
    let fixture = Fixture::new();
    let service = fixture.service(true);
    let sources = fixture.sources(&service);
    let activation = fixture.activation_bytes();

    assert!(matches!(
        service.consolidate_delete(DeleteConsolidation {
            sources: &sources,
            replacement_id: "replacement",
            replacement: &fixture.candidate,
            replacement_activation: None,
        }),
        Err(CatalogError::InvalidSource)
    ));
    assert!(!fixture.journal().exists());
    assert!(!fixture.registry.join("replacement").exists());
    assert_eq!(fixture.activation_bytes(), activation);
    fixture.assert_active(&sources, true);
    fixture.assert_sources_unchanged(DEPENDENCY);
    assert_shadow_active(&service);
}
