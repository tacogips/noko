use super::*;
use noko_registry::{
    catalog::{WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
    service::RegistryService,
};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            PublishedStepRoute, SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure,
            StepPublication,
        },
    },
};
use noko_session::{ExecutionId, SessionSnapshot, SessionStatus, StepExecution};
use noko_session::{SessionStore, StoreError};
use noko_workflow::model::{StepId, WorkflowId};
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{ValidatedStep, ValidationContext},
};
use std::{fs, future::Future, os::unix::fs::PermissionsExt, pin::Pin};

struct OwnedStore<'a> {
    store: &'a noko_store_sqlite::SqliteStore,
    admission: Value,
}
impl SessionStore for OwnedStore<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        match self.store.load(&snapshot.session_id) {
            Err(StoreError::NotFound) => self.store.create_owned_snapshot_with_admission(
                snapshot,
                "owner",
                "example",
                &self.admission,
            ),
            _ => self.store.save(snapshot),
        }
    }
}
struct Driver {
    ctx: Value,
    proposal: Value,
}
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        _snapshot: &'a SessionSnapshot,
        _execution_id: &'a ExecutionId,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let output = match step.step.id.as_str() {
                "context" => self.ctx.clone(),
                "proposer" => self.proposal.clone(),
                "apply" => return Err(StepFailure::from("apply intentionally failed".to_owned())),
                _ => return Err(StepFailure::from("unexpected step".to_owned())),
            };
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: Value::Null,
            })
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(match step.step.id.as_str() {
            "context" => Some(StepId::new("proposer").unwrap()),
            "proposer" => Some(StepId::new("apply").unwrap()),
            _ => None,
        })
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        let next_step_id = self.publish(step, snapshot, execution)?;
        Ok(StepPublication {
            deliver_accepted_output: next_step_id.is_some(),
            route: PublishedStepRoute {
                next_step_id,
                transition_label: None,
            },
            accepted_review: None,
            fanout: None,
        })
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    resources: Arc<ApplyHostResources>,
    catalog: Arc<Catalog>,
    store: Arc<SqliteStore>,
    session: SessionId,
    source: WorkflowSourcePin,
}
async fn fixture() -> Fixture {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let registry_path = root.join("temporary-workflows");
    let state = registry_path.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(root.join("project")).unwrap();
    fs::create_dir(root.join("history")).unwrap();
    fs::create_dir(registry_path.join("example")).unwrap();
    let raw = r#"{"description":"original","id":"example","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"},{"id":"proposer","kind":"agent"},{"id":"apply","kind":"plugin","pluginId":"noko/improve-workflow-apply"}],"steps":[{"id":"context","nodeId":"context","transitions":[{"toStepId":"proposer"}]},{"id":"proposer","nodeId":"proposer","transitions":[{"toStepId":"apply"}]},{"id":"apply","nodeId":"apply"}]}"#;
    fs::write(registry_path.join("example/workflow.json"), raw).unwrap();
    let registry = || {
        MutableRegistry::with_history_home(
            registry_path.clone(),
            root.clone(),
            root.join("history"),
        )
    };
    let catalog = Arc::new(Catalog::new(root.join("project"), root.clone(), registry()));
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "example".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let source = bundle.source_pin.unwrap();
    let document = catalog.open_pinned_definition(&source).unwrap();
    let service = Arc::new(RegistryService::with_shared_catalog(
        registry(),
        catalog.clone(),
    ));
    let pin = PinnedWorkflow {
        origin_id: source.origin_id.clone(),
        mutable_registry_digest: source.mutable_registry_digest.clone(),
        definition_revision: source.definition_revision.clone(),
    };
    let admission = json!({"version":3,"workflowSource":{"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    let db = root.join("database");
    fs::create_dir(&db).unwrap();
    fs::set_permissions(&db, fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&db).unwrap(),
    ));
    let ctx = json!({"status":"ok","baseRevision":pin.definition_revision,"originId":pin.origin_id,"definition":document.authored_view().unwrap(),"evidence":[{"id":"failure"}]});
    let proposal = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"replace","path":"/workflow.json/description","value":"improved"}]});
    let session = SessionId::new("session").unwrap();
    let definition = WorkflowDefinition::materialize(document.runtime.workflow.clone())
        .unwrap()
        .with_source_pin(source.clone());
    let preflight = PreflightRequest {
        definition,
        payloads: &document.runtime.node_payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(3),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let owned = OwnedStore {
        store: &store,
        admission,
    };
    let driver = Driver { ctx, proposal };
    let runtime = SequentialRun {
        store: &owned,
        clock: Arc::new(noko_clock::SystemClock),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let plugins = local_apply_plugins();
    let result = WorkflowRunner::default()
        .run_sequential(
            preflight,
            &ValidationContext {
                catalog: &plugins,
                actions: &[],
            },
            session.clone(),
            &runtime,
        )
        .await;
    assert!(result.is_err());
    let result = store.load(&session).unwrap();
    assert_eq!(result.status, SessionStatus::Failed);
    assert_eq!(result.executions.len(), 3);
    let resources = Arc::new(ApplyHostResources {
        owner: "owner".into(),
        origin: source.origin_id.clone(),
        workflow: WorkflowId::new("example").unwrap(),
        registry: registry(),
        service,
        plugins: local_apply_plugins(),
        actions: vec![],
        active: Arc::new(|_| true),
        excluded: Default::default(),
    });
    Fixture {
        _temp: temp,
        resources,
        catalog,
        store,
        session,
        source,
    }
}
impl Fixture {
    fn call(
        &self,
        principal: &ExecutionPrincipal,
        request: &LocalApplyRequest<'_>,
    ) -> Result<LocalApplyOutcome, LocalApplyError> {
        apply_local(
            principal,
            &self.resources,
            &self.catalog,
            &self.store,
            request,
            &CancellationToken::new(),
        )
    }
    fn propose(&self) -> LocalApplyOutcome {
        self.call(
            &principal(),
            &LocalApplyRequest {
                source_session_id: &self.session,
                mode: LocalApplyMode::Propose,
                change_set_id: None,
                expected_digest: None,
                proposal_id: None,
                reason: None,
            },
        )
        .unwrap()
    }
    fn apply(
        &self,
        outcome: &LocalApplyOutcome,
        digest: &str,
    ) -> Result<LocalApplyOutcome, LocalApplyError> {
        self.call(
            &principal(),
            &LocalApplyRequest {
                source_session_id: &self.session,
                mode: LocalApplyMode::Apply,
                change_set_id: Some(&outcome.change_set_id),
                expected_digest: Some(digest),
                proposal_id: Some(&outcome.proposal_id),
                reason: Some("reviewed"),
            },
        )
    }
}
fn principal() -> ExecutionPrincipal {
    ExecutionPrincipal::for_test("owner", Scope::Admin, true)
}
#[tokio::test]
async fn local_apply_proposes_change_set_without_mutation() {
    let f = fixture().await;
    let p = f.propose();
    assert_eq!(p.status, "proposed");
    assert!(p.expected_digest.is_some());
    assert!(
        f.store
            .definition_apply(&f.session, "owner")
            .unwrap()
            .is_none()
    );
    assert!(f.catalog.open_pinned_definition(&f.source).is_ok());
}
#[tokio::test]
async fn local_apply_publishes_reviewed_change_set() {
    let f = fixture().await;
    let p = f.propose();
    let r = f.apply(&p, p.expected_digest.as_deref().unwrap()).unwrap();
    assert_eq!(r.status, "applied");
    let record = f
        .store
        .definition_apply(&f.session, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(
        record.settlement,
        Some(DefinitionApplySettlement::Committed {
            new_revision: p.expected_digest.unwrap()
        })
    );
    assert!(record.fence.is_some());
    assert!(
        apply_dispatch::committed(&f.resources.service, &record.intent, "example")
            .unwrap()
            .is_some()
    );
}
#[tokio::test]
async fn local_apply_rejects_digest_mismatch_without_side_effects() {
    let f = fixture().await;
    let p = f.propose();
    assert!(matches!(
        f.apply(&p, "wrong"),
        Err(LocalApplyError::DigestMismatch)
    ));
    assert!(
        f.store
            .definition_apply(&f.session, "owner")
            .unwrap()
            .is_none()
    );
    assert!(f.catalog.open_pinned_definition(&f.source).is_ok());
}
#[tokio::test]
async fn local_apply_rejects_change_set_and_proposal_mismatch() {
    let f = fixture().await;
    let req = LocalApplyRequest {
        source_session_id: &f.session,
        mode: LocalApplyMode::Propose,
        change_set_id: Some("wrong"),
        expected_digest: None,
        proposal_id: None,
        reason: None,
    };
    assert!(matches!(
        f.call(&principal(), &req),
        Err(LocalApplyError::ChangeSetMismatch)
    ));
    let req = LocalApplyRequest {
        change_set_id: None,
        proposal_id: Some("wrong"),
        ..req
    };
    assert!(matches!(
        f.call(&principal(), &req),
        Err(LocalApplyError::ProposalMismatch)
    ));
}
#[tokio::test]
async fn local_apply_rejects_untrusted_principal_and_foreign_owner() {
    let f = fixture().await;
    let req = LocalApplyRequest {
        source_session_id: &f.session,
        mode: LocalApplyMode::Propose,
        change_set_id: None,
        expected_digest: None,
        proposal_id: None,
        reason: None,
    };
    assert!(matches!(
        f.call(
            &ExecutionPrincipal::for_test("owner", Scope::Admin, false),
            &req
        ),
        Err(LocalApplyError::Unauthorized)
    ));
    assert!(matches!(
        f.call(
            &ExecutionPrincipal::for_test("other", Scope::Admin, true),
            &req
        ),
        Err(LocalApplyError::SessionNotFound)
    ));
}
#[tokio::test]
async fn local_apply_replays_committed_change_set() {
    let f = fixture().await;
    let p = f.propose();
    let digest = p.expected_digest.as_deref().unwrap();
    f.apply(&p, digest).unwrap();
    assert!(f.apply(&p, digest).unwrap().replayed);
}
#[tokio::test]
async fn local_apply_rejects_stale_pin() {
    let f = fixture().await;
    f.resources
        .service
        .update_definition_for_origin(
            &WorkflowQuery {
                scope: WorkflowScope::User,
                name: "example".into(),
                origin_id: Some(f.source.origin_id.clone()),
                include_deactivated: false,
            },
            &f.source.definition_revision,
            &|_| false,
            &|raw| {
                Ok(String::from_utf8(raw.to_vec())
                    .unwrap()
                    .replace("original", "changed")
                    .into_bytes())
            },
        )
        .unwrap();
    let req = LocalApplyRequest {
        source_session_id: &f.session,
        mode: LocalApplyMode::Propose,
        change_set_id: None,
        expected_digest: None,
        proposal_id: None,
        reason: None,
    };
    assert!(matches!(
        f.call(&principal(), &req),
        Err(LocalApplyError::PinUnavailable)
    ));
}

#[tokio::test]
async fn local_apply_propose_reports_existing_applied_settlement() {
    let f = fixture().await;
    let proposal = f.propose();
    f.apply(&proposal, proposal.expected_digest.as_deref().unwrap())
        .unwrap();
    let reviewed = f.propose();
    assert_eq!(reviewed.status, "applied");
    assert_eq!(reviewed.expected_digest, proposal.expected_digest);
    assert_eq!(reviewed.change_set_id, proposal.change_set_id);
    assert!(reviewed.replayed);
}

#[test]
fn local_apply_maps_only_definition_conflict_to_rejection() {
    let output = map_publication_error(AdapterError("definition_conflict".into())).unwrap();
    assert_eq!(output["status"], "rejected");
    assert_eq!(output["reason"], "definition_conflict");
    assert!(map_publication_error(AdapterError("workflow operation unauthorized".into())).is_err());
}

#[tokio::test]
async fn local_apply_cancellation_does_not_reject_intent() {
    let f = fixture().await;
    let p = f.propose();
    let cancel = CancellationToken::new();
    let result = apply_local_impl(
        &principal(),
        &f.resources,
        &f.catalog,
        &f.store,
        &LocalApplyRequest {
            source_session_id: &f.session,
            mode: LocalApplyMode::Apply,
            change_set_id: Some(&p.change_set_id),
            expected_digest: p.expected_digest.as_deref(),
            proposal_id: Some(&p.proposal_id),
            reason: Some("reviewed"),
        },
        &cancel,
        &|after| {
            if !after {
                cancel.cancel();
            }
        },
    );
    assert!(matches!(result, Err(LocalApplyError::Unauthorized)));
    let record = f
        .store
        .definition_apply(&f.session, "owner")
        .unwrap()
        .unwrap();
    assert!(record.settlement.is_none());
    assert!(record.fence.is_none());
    assert_eq!(f.propose().status, "pending");
    assert_eq!(
        f.apply(&p, p.expected_digest.as_deref().unwrap())
            .unwrap()
            .status,
        "applied"
    );
}

#[tokio::test]
async fn local_apply_recovers_fenced_registry_receipt() {
    let f = fixture().await;
    let p = f.propose();
    let cancel = CancellationToken::new();
    let result = apply_local_impl(
        &principal(),
        &f.resources,
        &f.catalog,
        &f.store,
        &LocalApplyRequest {
            source_session_id: &f.session,
            mode: LocalApplyMode::Apply,
            change_set_id: Some(&p.change_set_id),
            expected_digest: p.expected_digest.as_deref(),
            proposal_id: Some(&p.proposal_id),
            reason: Some("reviewed"),
        },
        &cancel,
        &|after| {
            if after {
                cancel.cancel();
            }
        },
    );
    assert!(matches!(result, Err(LocalApplyError::Unauthorized)));
    let record = f
        .store
        .definition_apply(&f.session, "owner")
        .unwrap()
        .unwrap();
    assert!(record.settlement.is_none());
    assert!(record.fence.is_some());
    assert_eq!(
        apply_dispatch::committed(&f.resources.service, &record.intent, "example").unwrap(),
        record.fence
    );
    let recovered = f.apply(&p, p.expected_digest.as_deref().unwrap()).unwrap();
    assert_eq!(recovered.status, "applied");
    assert!(recovered.replayed);
    assert!(
        f.store
            .definition_apply(&f.session, "owner")
            .unwrap()
            .unwrap()
            .settlement
            .is_some()
    );
}
