use super::*;
use crate::{
    preflight::PreflightRequest,
    runner::execution::{SequentialRun, SequentialRunError, StagedStepOutput, StepFailure},
};
use noko_clock::FakeClock;
use noko_session::{
    ExecutionId, FailureKind, MemStore, SessionId, SessionSnapshot, SessionStore, StepExecution,
    StoreError,
};
use noko_workflow::{
    fanout::FanoutDeclaration,
    model::{NodeId, StepId, WorkflowDefinition, WorkflowId},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

#[path = "external_graph_tests.rs"]
mod graph;

struct Driver;
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}
struct Resolver {
    definition: Option<WorkflowDefinition>,
    catalog: PluginCatalog,
}
impl ExternalCalleeResolver for Resolver {
    fn resolve(&self, _: &CalleeRequest<'_>) -> Result<CalleeDefinition, CalleeResolutionError> {
        Ok(CalleeDefinition {
            definition: self
                .definition
                .clone()
                .ok_or(CalleeResolutionError::Unknown)?,
            payloads: NodePayloads::new(),
            authority: "test".into(),
        })
    }
    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.catalog,
            actions: &[],
        }
    }
    fn driver(
        &self,
        _: &crate::preflight::ValidatedRun,
        _: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        Ok(Arc::new(Driver))
    }
}
fn definition(value: serde_json::Value) -> WorkflowDefinition {
    WorkflowDefinition::materialize(serde_json::from_value(value).unwrap()).unwrap()
}
fn callee() -> WorkflowDefinition {
    definition(json!({"id":"callee", "nodes":[{"id":"entry", "kind":"agent"}]}))
}
fn admit(
    def: Option<WorkflowDefinition>,
    decl: FanoutDeclaration,
    timeout: Option<u64>,
) -> Result<ResolvedCallee, SequentialRunError> {
    let resolver = Resolver {
        definition: def,
        catalog: PluginCatalog::default(),
    };
    admit_callee(
        &WorkflowRunner::default(),
        &resolver,
        &WorkflowId::new("caller").unwrap(),
        None,
        &decl,
        false,
        &WorkflowId::new("callee").unwrap(),
        &StepId::new("entry").unwrap(),
        timeout,
        Default::default(),
    )
}
fn blocked(result: Result<ResolvedCallee, SequentialRunError>, expected: &str) {
    match result {
        Err(SequentialRunError::Step(error)) => {
            assert_eq!(error.kind, FailureKind::PolicyBlocked);
            assert!(error.message.contains(expected), "{}", error.message);
        }
        _ => panic!("expected policy block: {expected}"),
    }
}
#[test]
fn unknown_callee_is_policy_blocked() {
    blocked(
        admit(None, FanoutDeclaration::default(), None),
        "external_callee_unknown",
    );
}
#[test]
fn callee_preflight_accepts_nested_transition() {
    let def = definition(
        json!({"id":"callee", "nodes":[{"id":"entry", "kind":"agent"}], "transitions":[{"fromStepId":"entry","target":{"kind":"fanout","targetStepId":"remote","joinStepId":"entry","externalWorkflowId":"other","fanoutDecl":{"groupId":"g","itemsFrom":"/items","branches":[]}}}]}),
    );
    assert!(admit(Some(def), FanoutDeclaration::default(), None).is_ok());
}

#[test]
fn a_calling_callee_is_admitted_unless_a_read_only_proof_is_required() {
    let def = definition(
        json!({"id":"callee", "nodes":[{"id":"entry", "kind":"agent",
            "agentSandbox":"read-only", "agentToolPolicy":{"preset":"none"}}], "transitions":[{"fromStepId":"entry","target":{"kind":"crossWorkflow","workflowId":"other","entryStepId":"remote","resumeStepId":"entry"}}]}),
    );
    assert!(admit(Some(def.clone()), FanoutDeclaration::default(), None).is_ok());
    let concurrent = FanoutDeclaration {
        concurrency: Some(2),
        ..Default::default()
    };
    blocked(
        admit(Some(def), concurrent, None),
        "a transition leaves the local branch chain",
    );
}

#[test]
fn read_only_rejection_of_a_callee_names_the_step_node_and_missing_proof() {
    use noko_workflow::fanout::{FanoutWriteOwnership, FanoutWriteOwnershipMode};
    let owned = |mode| FanoutDeclaration {
        write_ownership: Some(FanoutWriteOwnership {
            mode,
            paths: vec![],
            directories: vec![],
        }),
        ..Default::default()
    };
    blocked(
        admit(
            Some(callee()),
            owned(FanoutWriteOwnershipMode::ReadOnly),
            None,
        ),
        "write_ownership_read_only_violated (step 'entry' (node 'entry') lacks a read-only proof: \
         agentSandbox is not \"read-only\")",
    );
    match admit(
        Some(callee()),
        owned(FanoutWriteOwnershipMode::IsolatedWorkspace),
        None,
    ) {
        Err(SequentialRunError::Step(error)) => {
            assert_eq!(error.message, "isolated_workspace_unsupported");
        }
        _ => panic!("expected a policy rejection"),
    }
}

#[test]
fn write_callee_with_concurrency_two_rejected() {
    let decl = FanoutDeclaration {
        concurrency: Some(2),
        ..Default::default()
    };
    blocked(
        admit(Some(callee()), decl, None),
        "concurrency_requires_read_only",
    );
}
#[test]
fn timeout_callee_without_timeout_support_rejected() {
    blocked(
        admit(Some(callee()), FanoutDeclaration::default(), Some(10)),
        "step timeout requires a verified cancellation contract",
    );
    assert!(admit(Some(callee()), FanoutDeclaration::default(), None).is_ok());
}
#[test]
fn digest_is_stable_and_payload_sensitive() {
    let def = callee();
    let mut payloads = NodePayloads::new();
    let digest = callee_digest(&def, &payloads);
    assert_eq!(digest, callee_digest(&def, &payloads));
    payloads.insert(NodeId::new("entry").unwrap(), json!({"input":"changed"}));
    assert_ne!(digest, callee_digest(&def, &payloads));
}
#[test]
fn digest_ignores_only_the_name_of_a_capture_directory() {
    let def = callee();
    let digest = |path: &str| {
        let mut payloads = NodePayloads::new();
        let node = NodeId::new("entry").unwrap();
        payloads.insert(node, json!({"command": {"scriptPath": path}}));
        callee_digest(&def, &payloads)
    };
    let path = |capture: char, script: &str| {
        let name = capture.to_string().repeat(32);
        format!("/h/noko-temporary-snapshot-{name}/root/capture/{script}")
    };
    assert_eq!(digest(&path('a', "run.sh")), digest(&path('b', "run.sh")));
    assert_ne!(digest(&path('a', "run.sh")), digest(&path('a', "other.sh")));
    assert_ne!(
        digest("/h/noko-temporary-snapshot-x/run.sh"),
        digest("/h/noko-temporary-snapshot-y/run.sh"),
    );
}
#[tokio::test]
async fn missing_resolver_blocks_entry() {
    let def = definition(
        json!({"id":"caller", "nodes":[{"id":"source","kind":"agent"},{"id":"join","kind":"agent"}], "transitions":[{"fromStepId":"source","target":{"kind":"fanout","targetStepId":"entry","joinStepId":"join","externalWorkflowId":"callee","fanoutDecl":{"groupId":"g","itemsFrom":"/items","branches":[]}}}]}),
    );
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = || PreflightRequest {
        definition: def.clone(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: None,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runner = WorkflowRunner::default();
    assert!(runner.prepare(request(), &context).is_ok());
    let store = MemStore::new();
    let driver = Driver;
    let session = SessionId::new("missing-resolver").unwrap();
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    match runner
        .run_sequential(request(), &context, session.clone(), &runtime)
        .await
    {
        Err(SequentialRunError::Step(error)) => {
            assert_eq!(error.kind, FailureKind::PolicyBlocked);
            assert!(
                error
                    .message
                    .contains("external fanout requires a trusted callee resolver")
            );
        }
        other => panic!("unexpected result: {other:?}"),
    }
    assert!(matches!(store.load(&session), Err(StoreError::NotFound)));
}

#[test]
fn admit_entry_accepts_resolved_callee() {
    let def = definition(
        json!({"id":"caller", "nodes":[{"id":"source","kind":"agent"},{"id":"join","kind":"agent"}], "transitions":[{"fromStepId":"source","target":{"kind":"fanout","targetStepId":"entry","joinStepId":"join","externalWorkflowId":"callee","fanoutDecl":{"groupId":"g","itemsFrom":"/items","branches":[]}}}]}),
    );
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let resolver = Arc::new(Resolver {
        definition: Some(callee()),
        catalog: PluginCatalog::default(),
    });
    let driver = WithExternalCallees {
        inner: Driver,
        resolver,
    };
    let store = MemStore::new();
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let runner = WorkflowRunner::default();
    let validated = runner
        .prepare(
            PreflightRequest {
                definition: def,
                payloads: &payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps: None,
                max_loop_iterations: 0,
                stall_recovery: None,
                supports_live_cross_workflow: false,
            },
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
    assert!(admit_entry(&runner, &validated.workflow, &runtime).is_ok());
}

#[tokio::test]
async fn a_direct_callee_failing_preflight_rejects_the_run_without_a_session() {
    let caller = definition(
        json!({"id":"caller", "nodes":[{"id":"source","kind":"agent"}], "transitions":[{"fromStepId":"source","target":{"kind":"crossWorkflow","workflowId":"callee","entryStepId":"entry","resumeStepId":"source"}}]}),
    );
    let invalid = definition(
        json!({"id":"callee", "nodes":[{"id":"entry","kind":"agent"}], "transitions":[{"fromStepId":"entry","target":{"kind":"local","toStepId":"ghost"}}]}),
    );
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = || PreflightRequest {
        definition: caller.clone(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: None,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: true,
    };
    let runner = WorkflowRunner::default();
    assert!(runner.prepare(request(), &context).is_ok());
    let driver = WithExternalCallees {
        inner: Driver,
        resolver: Arc::new(Resolver {
            definition: Some(invalid),
            catalog: PluginCatalog::default(),
        }),
    };
    let store = MemStore::new();
    let session = SessionId::new("invalid-callee").unwrap();
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    match runner
        .run_sequential(request(), &context, session.clone(), &runtime)
        .await
    {
        Err(SequentialRunError::Step(error)) => {
            assert_eq!(error.kind, FailureKind::PolicyBlocked);
            assert_eq!(error.message, "external_callee_preflight");
        }
        other => panic!("unexpected result: {other:?}"),
    }
    assert!(matches!(store.load(&session), Err(StoreError::NotFound)));
}
