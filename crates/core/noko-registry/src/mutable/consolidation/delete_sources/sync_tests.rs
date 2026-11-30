use super::{MutableError, ObservedParent};
use crate::{
    activation::{ActivationRecord, ActivationStore, OriginId},
    catalog::{Catalog, CatalogError, WorkflowQuery, WorkflowScope},
    coordinator::consolidate::{DeleteConsolidation, DeleteConsolidationEvent as Event},
    mutable::MutableRegistry,
    reglock::Held,
    service::RegistryService,
};
use noko_flock::LockRegistry;
use noko_fsafe::{FaultPoint, FsafeError};
use std::{
    cell::RefCell,
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::PathBuf,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SyncEvent {
    Attempt(ObservedParent),
    Complete(ObservedParent),
}

struct Trace {
    fail_once: Option<ObservedParent>,
    events: Vec<SyncEvent>,
}

thread_local! {
    static TRACE: RefCell<Option<Trace>> = const { RefCell::new(None) };
}

pub(super) fn before_sync(parent: ObservedParent) -> Result<(), FsafeError> {
    TRACE.with_borrow_mut(|trace| {
        if let Some(trace) = trace {
            trace.events.push(SyncEvent::Attempt(parent));
            if trace.fail_once == Some(parent) {
                trace.fail_once = None;
                return Err(FsafeError::FaultInjected(
                    FaultPoint::BeforeDirSync,
                    format!("{parent:?}"),
                ));
            }
        }
        Ok(())
    })
}

pub(super) fn after_sync(parent: ObservedParent) {
    TRACE.with_borrow_mut(|trace| {
        if let Some(trace) = trace {
            trace.events.push(SyncEvent::Complete(parent));
        }
    });
}

fn trace_once(fail_once: Option<ObservedParent>) {
    assert!(
        TRACE
            .replace(Some(Trace {
                fail_once,
                events: Vec::new(),
            }))
            .is_none()
    );
}

fn trace_events() -> Vec<SyncEvent> {
    TRACE.take().unwrap().events
}

struct Fixture {
    _temp: tempfile::TempDir,
    temp: PathBuf,
    home: PathBuf,
    registry: PathBuf,
    candidate: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let temp = directory.path().canonicalize().unwrap();
        let home = temp.join("home");
        let registry = home.join("temporary-workflows");
        let candidate = temp.join("candidate");
        let state = registry.join(".registry-state");
        for path in [
            state.join("locks"),
            state.join("transactions"),
            home.join("history"),
            home.join("workflow-state"),
            temp.join("project"),
            candidate.clone(),
        ] {
            fs::create_dir_all(path).unwrap();
        }
        for path in [
            state.clone(),
            state.join("transactions"),
            home.join("workflow-state"),
        ] {
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        for name in ["alpha", "beta"] {
            let path = registry.join(name);
            fs::create_dir(&path).unwrap();
            fs::write(path.join("workflow.json"), format!(r#"{{"id":"{name}"}}"#)).unwrap();
        }
        fs::write(candidate.join("workflow.json"), br#"{"id":"replacement"}"#).unwrap();
        Self {
            _temp: directory,
            temp,
            home,
            registry,
            candidate,
        }
    }

    fn owner(&self) -> MutableRegistry {
        MutableRegistry::with_history_home(
            self.registry.clone(),
            self.temp.clone(),
            self.home.join("history"),
        )
    }

    fn service(&self) -> RegistryService {
        RegistryService::with_catalog(
            self.owner(),
            Catalog::new(self.temp.join("project"), self.home.clone(), self.owner()),
        )
    }

    fn sources(&self) -> [WorkflowQuery; 2] {
        ["alpha", "beta"].map(|name| {
            let mut query = WorkflowQuery {
                scope: WorkflowScope::Auto,
                name: name.into(),
                origin_id: None,
                include_deactivated: true,
            };
            query.origin_id = Some(self.service().resolve(&query).unwrap().candidate.origin_id);
            query
        })
    }

    fn set_prior_activation(&self, source: &WorkflowQuery) {
        let store = ActivationStore::new(self.home.join("workflow-state"));
        let mut guard = Held::new();
        guard
            .acquire_activation(&LockRegistry::new(), &store.lock_path())
            .unwrap();
        store
            .set(
                &guard,
                OriginId(origin(source).into()),
                Some(ActivationRecord {
                    reason: "prior".into(),
                }),
            )
            .unwrap();
    }

    fn stop(&self, sources: &[WorkflowQuery], at: Event) {
        let mut reached = false;
        let result = self.service().consolidate_delete_with_hook(
            DeleteConsolidation {
                sources,
                replacement_id: "replacement",
                replacement: &self.candidate,
                replacement_activation: None,
            },
            |event| {
                if event == at {
                    reached = true;
                    return Err(MutableError::WouldBlock);
                }
                Ok(())
            },
        );
        assert!(reached, "{result:?}");
        assert!(matches!(
            result,
            Err(CatalogError::Mutable(MutableError::WouldBlock))
        ));
    }

    fn transaction(&self) -> PathBuf {
        self.registry.join(".registry-state/consolidation")
    }

    fn journal(&self) -> PathBuf {
        self.transaction().join("pending.json")
    }

    fn activation(&self) -> PathBuf {
        self.home.join("workflow-state/activation.json")
    }

    fn reopen(&self) -> Result<crate::mutable::MutableBundle, MutableError> {
        self.owner().open("replacement", &|_| true)
    }
}

fn origin(query: &WorkflowQuery) -> &str {
    query.origin_id.as_deref().unwrap()
}

fn expect_fault(result: Result<crate::mutable::MutableBundle, MutableError>) {
    assert!(matches!(
        result,
        Err(MutableError::Filesystem(FsafeError::FaultInjected(
            FaultPoint::BeforeDirSync,
            _
        )))
    ));
}

fn completed_pair(first: ObservedParent, second: ObservedParent) -> [SyncEvent; 4] {
    [
        SyncEvent::Attempt(first),
        SyncEvent::Complete(first),
        SyncEvent::Attempt(second),
        SyncEvent::Complete(second),
    ]
}

#[test]
fn replay_syncs_both_observed_move_parents_before_activation_and_commit() {
    use ObservedParent::{MovedBackups, MovedRegistry};
    let f = Fixture::new();
    let sources = f.sources();
    f.set_prior_activation(&sources[0]);
    f.stop(&sources, Event::SourceBackedUp("alpha".into()));
    let journal = fs::read(f.journal()).unwrap();
    let activation = fs::read(f.activation()).unwrap();
    let backup = f.transaction().join("backups").join(origin(&sources[0]));
    let backup_inode = fs::metadata(&backup).unwrap().ino();

    trace_once(Some(MovedBackups));
    expect_fault(f.reopen());
    assert_eq!(
        trace_events(),
        completed_pair(MovedRegistry, MovedBackups)[..3]
    );
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert_eq!(fs::read(f.activation()).unwrap(), activation);
    assert_eq!(fs::metadata(&backup).unwrap().ino(), backup_inode);
    assert!(f.registry.join("beta").is_dir());

    trace_once(None);
    assert!(f.reopen().is_ok());
    assert_eq!(trace_events(), completed_pair(MovedRegistry, MovedBackups));
    assert!(!f.journal().exists());
    assert!(!f.registry.join("beta").exists());
}

#[test]
fn replay_syncs_both_observed_removal_parents_before_unlink() {
    use ObservedParent::{RemovedBackups, RemovedRetirement};
    let f = Fixture::new();
    let sources = f.sources();
    f.set_prior_activation(&sources[0]);
    f.stop(&sources, Event::BackupRetired("beta".into()));
    let retired = f.transaction().join("retirement").join(origin(&sources[1]));
    fs::remove_dir_all(retired).unwrap();
    let journal = fs::read(f.journal()).unwrap();
    let activation = fs::read(f.activation()).unwrap();

    trace_once(Some(RemovedRetirement));
    expect_fault(f.reopen());
    assert_eq!(
        trace_events(),
        completed_pair(RemovedBackups, RemovedRetirement)[..3]
    );
    assert_eq!(fs::read(f.journal()).unwrap(), journal);
    assert_eq!(fs::read(f.activation()).unwrap(), activation);
    assert!(f.registry.join("replacement").is_dir());

    trace_once(None);
    assert!(f.reopen().is_ok());
    let pair = completed_pair(RemovedBackups, RemovedRetirement);
    assert_eq!(trace_events(), [pair, pair].concat());
    assert!(!f.journal().exists());
}
