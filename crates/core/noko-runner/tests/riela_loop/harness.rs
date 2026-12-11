use std::{
    collections::{BTreeMap, VecDeque},
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Duration,
};

use noko_clock::{Clock, FakeClock};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::MonitoredOutput,
        execution::{
            PublishedStepRoute, SequentialRun, SequentialRunError, StagedStepOutput,
            StepExecutionDriver, StepFailure, StepPublication,
        },
        local_routes::LocalRoutePublisher,
    },
};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, SessionId, SessionSnapshot, SessionStatus,
    SessionStore, StepExecution,
};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
    schema,
};
use noko_workflow::{
    model::{StepId, WorkflowDefinition, WorkflowId},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

/// One scripted attempt of a step.
#[derive(Clone)]
pub enum Attempt {
    Output(Value),
    Fail(FailureKind),
}

pub fn finding(id: &str) -> Value {
    json!({"id": id, "severity": "high", "filePath": "src/a.rs", "message": format!("finding {id}")})
}

/// A completion-review output carrying a `loopGate` object.
pub fn gate(decision: &str, findings: &[&str]) -> Attempt {
    let findings: Vec<Value> = findings.iter().map(|id| finding(id)).collect();
    Attempt::Output(json!({
        "when": {"needs_work": decision == "needs_work", "accepted": decision == "accepted"},
        "payload": {
            "decision": decision,
            "loopGate": {
                "gateId": "implementation-review",
                "decision": decision,
                "blockingFindings": findings,
            }
        }
    }))
}

pub fn step(id: &str, transitions: &[(&str, Option<&str>)]) -> Value {
    let transitions: Vec<Value> = transitions
        .iter()
        .map(|(to, label)| match label {
            Some(label) => json!({"toStepId": to, "label": label}),
            None => json!({"toStepId": to}),
        })
        .collect();
    let mut step = json!({"id": id, "nodeId": format!("{id}-node")});
    if !transitions.is_empty() {
        step["transitions"] = Value::Array(transitions);
    }
    step
}

pub fn gate_step(id: &str, transitions: &[(&str, Option<&str>)]) -> Value {
    let mut step = step(id, transitions);
    step["loop"] = json!({"role": "gate", "gateId": "implementation-review"});
    step
}

pub fn workflow(loop_block: Option<Value>, steps: Vec<Value>) -> Value {
    let nodes: Vec<Value> = steps
        .iter()
        .map(
            |step| json!({"id": step["nodeId"], "kind": "agent", "jsonSchema": {"type": "object"}}),
        )
        .collect();
    let mut workflow = json!({
        "id": "fixture",
        "defaults": {"maxLoopIterations": 20},
        "nodes": nodes,
        "steps": steps,
    });
    if let Some(block) = loop_block {
        workflow["loop"] = block;
    }
    workflow
}

/// The `review -> finalize -> done` shape used by `DefaultLoopGuardTests`.
pub fn review_workflow(loop_block: Option<Value>) -> Value {
    workflow(
        loop_block,
        vec![
            gate_step(
                "review",
                &[
                    ("review", Some("needs_work")),
                    ("finalize", Some("!needs_work && !needs_replan")),
                ],
            ),
            step("finalize", &[("done", None)]),
            step("done", &[]),
        ],
    )
}

struct Driver {
    script: Mutex<BTreeMap<String, VecDeque<Attempt>>>,
    inputs: Mutex<Vec<(String, Vec<Value>)>>,
    publisher: LocalRoutePublisher,
    clock: Arc<FakeClock>,
    elapsed_per_step: Duration,
}

impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        let id = step.step.id.to_string();
        let inbox = snapshot
            .messages
            .iter()
            .filter(|message| message.to_step_id == step.step.id)
            .map(|message| message.payload.clone())
            .collect();
        self.inputs.lock().unwrap().push((id.clone(), inbox));
        self.clock.advance(self.elapsed_per_step);
        let attempt = self
            .script
            .lock()
            .unwrap()
            .get_mut(&id)
            .and_then(VecDeque::pop_front)
            .unwrap_or_else(|| {
                Attempt::Output(json!({"when": {"always": true}, "payload": {"status": "ok"}}))
            });
        Box::pin(async move {
            match attempt {
                Attempt::Output(output) => {
                    self.publisher.validate_in_session(step, snapshot, output)
                }
                Attempt::Fail(kind) => Err(StepFailure {
                    kind,
                    message: "scripted failure".into(),
                    rerun_restart: None,
                    teardown: None,
                }),
            }
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.publisher.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.publisher.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.publisher.publish_step(step, snapshot, execution)
    }
}

pub struct Case {
    pub workflow: Value,
    pub script: Vec<(&'static str, Vec<Attempt>)>,
    pub max_steps: Option<u64>,
    pub metadata: Value,
    pub elapsed_per_step: Duration,
}

impl Case {
    pub fn new(workflow: Value, max_steps: u64) -> Self {
        Self {
            workflow,
            script: Vec::new(),
            max_steps: Some(max_steps),
            metadata: json!({}),
            elapsed_per_step: Duration::ZERO,
        }
    }

    pub fn script(mut self, step: &'static str, attempts: Vec<Attempt>) -> Self {
        self.script.push((step, attempts));
        self
    }

    /// Run through both the unclaimed and the claimed runner paths and require
    /// the same observable result from each.
    pub async fn run(&self) -> Outcome {
        let unclaimed = self.run_path(false).await;
        let claimed = self.run_path(true).await;
        assert_eq!(
            unclaimed.summary(),
            claimed.summary(),
            "claimed path differs"
        );
        claimed
    }

    async fn run_path(&self, claimed: bool) -> Outcome {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let definition = || {
            let source = noko_workflow::validate::validate_authored_bytes(
                &serde_json::to_vec(&self.workflow).unwrap(),
            )
            .unwrap();
            WorkflowDefinition::materialize(source).unwrap()
        };
        let validated = DefaultValidator
            .validate_with_payloads(definition(), &payloads, &context)
            .unwrap();
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let driver = Driver {
            script: Mutex::new(
                self.script
                    .iter()
                    .map(|(step, attempts)| ((*step).to_owned(), attempts.clone().into()))
                    .collect(),
            ),
            inputs: Mutex::default(),
            publisher: LocalRoutePublisher::new(Arc::new(validated), &payloads).unwrap(),
            clock: clock.clone(),
            elapsed_per_step: self.elapsed_per_step,
        };
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let request = PreflightRequest {
            definition: definition(),
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: self.max_steps,
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let id = SessionId::new("fixture-loop").unwrap();
        let result = if claimed {
            let now = clock.now();
            let initial = SessionSnapshot {
                session_id: id.clone(),
                root_session_id: id.clone(),
                parent_session_id: None,
                workflow_id: WorkflowId::new("fixture").unwrap(),
                status: SessionStatus::Created,
                failure_kind: None,
                current_step_id: Some(
                    StepId::new(self.workflow["steps"][0]["id"].as_str().unwrap()).unwrap(),
                ),
                created_at: now,
                updated_at: now,
                executions: vec![],
                messages: vec![],
                variables: json!({}),
                recovery_lineage: None,
                metadata: self.metadata.clone(),
            };
            attempt_proof::create_claimed(
                &store,
                &initial,
                "owner",
                "fixture",
                &json!({}),
                "generation",
            )
            .unwrap();
            let claim = ClaimedStore::bind(&store, &initial, "owner", "generation").unwrap();
            WorkflowRunner::default()
                .run_sequential_claimed_fresh(request, &context, initial, &runtime, &store, &claim)
                .await
        } else {
            WorkflowRunner::default()
                .run_sequential_with_initial_state_published(
                    request,
                    &context,
                    id.clone(),
                    &runtime,
                    (json!({}), self.metadata.clone()),
                    &store,
                )
                .await
        };
        Outcome {
            snapshot: store.load(&id).unwrap(),
            inputs: driver.inputs.into_inner().unwrap(),
            result: result.map(|_| ()),
        }
    }
}

#[derive(Debug, PartialEq)]
struct Summary<'a> {
    steps: Vec<&'a str>,
    statuses: Vec<ExecutionStatus>,
    status: SessionStatus,
    failure: Option<FailureKind>,
    messages: usize,
    current_step_id: Option<&'a StepId>,
}

pub struct Outcome {
    pub snapshot: SessionSnapshot,
    /// Per dispatched step, the message payloads addressed to it.
    pub inputs: Vec<(String, Vec<Value>)>,
    pub result: Result<(), SequentialRunError>,
}

impl Outcome {
    pub fn steps(&self) -> Vec<&str> {
        self.snapshot
            .executions
            .iter()
            .map(|execution| execution.step_id.as_str())
            .collect()
    }

    pub fn statuses(&self) -> Vec<ExecutionStatus> {
        self.snapshot
            .executions
            .iter()
            .map(|execution| execution.status)
            .collect()
    }

    pub fn state(&self) -> (SessionStatus, Option<FailureKind>) {
        (self.snapshot.status, self.snapshot.failure_kind.clone())
    }

    pub fn stalls(&self) -> Vec<Value> {
        self.snapshot.metadata["loopStall"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    pub fn events(&self) -> Vec<Value> {
        self.snapshot.metadata["runEvents"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    fn summary(&self) -> Summary<'_> {
        let (status, failure) = self.state();
        Summary {
            steps: self.steps(),
            statuses: self.statuses(),
            status,
            failure,
            messages: self.snapshot.messages.len(),
            current_step_id: self.snapshot.current_step_id.as_ref(),
        }
    }
}
