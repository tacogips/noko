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
        &WorkflowId::new("callee").unwrap(),
        &StepId::new("entry").unwrap(),
        timeout,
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
fn nested_dispatch_callee_rejected() {
    let def = definition(
        json!({"id":"callee", "nodes":[{"id":"entry", "kind":"agent"}], "transitions":[{"fromStepId":"entry","target":{"kind":"fanout","targetStepId":"remote","joinStepId":"entry","externalWorkflowId":"other","fanoutDecl":{"groupId":"g","itemsFrom":"/items","branches":[]}}}]}),
    );
    blocked(
        admit(Some(def), FanoutDeclaration::default(), None),
        "external_callee_nested_dispatch",
    );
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
