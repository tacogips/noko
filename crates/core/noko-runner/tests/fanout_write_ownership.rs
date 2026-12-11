#![cfg(unix)]

use noko_clock::FakeClock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            FanoutPublication, PublishedStepRoute, SequentialRun, StagedStepOutput,
            StepExecutionDriver, StepFailure, StepPublication,
        },
    },
};
use noko_session::{ExecutionId, SessionId, SessionSnapshot, SessionStatus, StepExecution};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
    schema,
};
use noko_workflow::{
    fanout::FanoutDeclaration,
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct Writer {
    root: PathBuf,
    mode: &'static str,
    active: AtomicUsize,
    peak: AtomicUsize,
    rendezvous: tokio::sync::Barrier,
}

impl StepExecutionDriver for Writer {
    fn max_fanout_concurrency(&self) -> usize {
        2
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let output = match step.step.id.as_str() {
                "src" => json!({"items":["alpha","beta"]}),
                "work" => {
                    let active = self.active.fetch_add(1, Ordering::SeqCst) + 1;
                    self.peak.fetch_max(active, Ordering::SeqCst);
                    tokio::time::timeout(std::time::Duration::from_secs(5), self.rendezvous.wait())
                        .await
                        .expect("both writers must run concurrently");
                    let name = snapshot.variables["fanout"]["item"].as_str().unwrap();
                    std::fs::write(self.root.join(name), name).unwrap();
                    self.active.fetch_sub(1, Ordering::SeqCst);
                    json!({"written":name})
                }
                "join" => json!({"done":true}),
                _ => unreachable!(),
            };
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<StepPublication, String> {
        Ok(StepPublication {
            route: PublishedStepRoute {
                next_step_id: (step.step.id.as_str() != "join")
                    .then(|| StepId::new("join").unwrap()),
                transition_label: None,
            },
            deliver_accepted_output: step.step.id.as_str() == "work",
            accepted_review: None,
            fanout: (step.step.id.as_str() == "src").then(|| FanoutPublication {
                declaration: FanoutDeclaration {
                    group_id: Some("g".into()),
                    items_from: Some("/items".into()),
                    concurrency: Some(2),
                    write_ownership: Some(
                        serde_json::from_value(if self.mode == "disjoint-paths" {
                            json!({"mode":self.mode,"paths":["alpha","beta"]})
                        } else {
                            json!({"mode":self.mode})
                        })
                        .unwrap(),
                    ),
                    ..Default::default()
                },
                target_step_id: StepId::new("work").unwrap(),
                external: None,
                read_only: false,
                cross_workflow: false,
            }),
        })
    }
}

async fn run_writers(mode: &'static str) -> (SessionSnapshot, usize) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = dir.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&root).unwrap());
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}}]})).unwrap()).unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: definition.clone(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(5),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let id = SessionId::new("parent").unwrap();
    let now = chrono::Utc::now();
    let initial = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: definition.authored().id.clone(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(StepId::new("src").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "gen").unwrap();
    let claim = ClaimedStore::bind(&store, &initial, "owner", "gen").unwrap();
    let driver = Writer {
        root: root.clone(),
        mode,
        active: AtomicUsize::new(0),
        peak: AtomicUsize::new(0),
        rendezvous: tokio::sync::Barrier::new(2),
    };
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(now)),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential_claimed_fresh(request, &validation, initial, &runtime, &store, &claim)
        .await
        .unwrap();
    assert_eq!(
        std::fs::read_to_string(root.join("alpha")).unwrap(),
        "alpha"
    );
    assert_eq!(std::fs::read_to_string(root.join("beta")).unwrap(), "beta");
    (result, driver.peak.load(Ordering::SeqCst))
}

#[tokio::test]
async fn disjoint_paths_allows_concurrent_writers_and_join() {
    let (result, peak) = run_writers("disjoint-paths").await;
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(peak, 2);
    assert!(
        result
            .messages
            .iter()
            .any(|message| message.payload["fanoutJoin"]["allBranchesCompleted"] == true)
    );
}

#[tokio::test]
async fn shared_workspace_allows_concurrent_writers_and_join() {
    let (result, peak) = run_writers("shared-workspace").await;
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(peak, 2);
    assert!(
        result
            .messages
            .iter()
            .any(|message| message.payload["fanoutJoin"]["allBranchesCompleted"] == true)
    );
}
