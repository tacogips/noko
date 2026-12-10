//! `maxTotalTokens` through the monitored agent path with a mock backend that
//! reports usage as the adapters do.

use std::{collections::BTreeMap, os::unix::fs::PermissionsExt, sync::Arc, time::Duration};

use noko_clock::FakeClock;
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
    },
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind},
        execution::SequentialRun,
        local_routes::LocalRoutePublisher,
    },
};
use noko_session::{
    AdapterFuture, FailureKind, NodeOutcome, NodePayload, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, ToolPolicy, ToolPolicyPreset,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, WorkflowDefinition},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidationContext},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::harness::{step, workflow};

struct Backend(Option<Value>);
impl MonitoredNodeAdapter for Backend {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if let Some(usage) = &self.0 {
                ctx.events
                    .on_event(ObservedBackendEvent {
                        kind: "usage".into(),
                        is_heartbeat: false,
                        backend_session_id: None,
                        streamed_text_delta: None,
                        payload: usage.clone(),
                        observed_at: chrono::Utc::now(),
                    })
                    .await?;
            }
            Ok(NodeOutcome {
                output: json!({"when": {"always": true}, "payload": {"status": "ok"}}),
            })
        })
    }
}

struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

/// Three agent steps under a ten-token budget.
async fn run(action: &str, usage: Option<Value>) -> SessionSnapshot {
    let authored = workflow(
        Some(json!({"budget": {"maxTotalTokens": 10, "onExceeded": action}})),
        vec![
            step("a", &[("b", None)]),
            step("b", &[("c", None)]),
            step("c", &[]),
        ],
    );
    let definition = || {
        WorkflowDefinition::materialize(serde_json::from_value(authored.clone()).unwrap()).unwrap()
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let validated = DefaultValidator
        .validate_with_payloads(definition(), &payloads, &context)
        .unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let backend = Arc::new(Backend(usage));
    let nodes = ["a-node", "b-node", "c-node"]
        .into_iter()
        .map(|node| {
            (
                NodeId::new(node).unwrap(),
                MonitoredConfig {
                    kind: MonitoredKind::Agent {
                        adapter: backend.clone(),
                        force_read_only: false,
                    },
                    payload: NodePayload {
                        input: Value::Null,
                        tool_policy: ToolPolicy {
                            preset: ToolPolicyPreset::Default,
                        },
                    },
                    stall: noko_workflow::model::policy::resolve_stall_recovery(
                        None, None, None, None,
                    ),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                },
            )
        })
        .collect::<BTreeMap<_, _>>();
    let driver = MonitoredDriver {
        nodes,
        clock: clock.clone(),
        receipt: Arc::new(Receipt),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(LocalRoutePublisher::new(Arc::new(validated), &payloads).unwrap()),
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
        max_steps: Some(8),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let id = SessionId::new("fixture-budget").unwrap();
    // The failed budget run returns the failed snapshot or an error; the store
    // is the observable result either way.
    let _ = WorkflowRunner::default()
        .run_sequential(request, &context, id.clone(), &runtime)
        .await;
    store.load(&id).unwrap()
}

fn tokens(snapshot: &SessionSnapshot) -> Vec<i64> {
    snapshot
        .executions
        .iter()
        .map(|execution| execution.tokens)
        .collect()
}

#[tokio::test]
async fn reported_usage_is_recorded_and_trips_the_token_budget() {
    let usage = json!({"input_tokens": 5, "output_tokens": 3, "total_tokens": 8});
    let failed = run("fail", Some(usage.clone())).await;
    assert_eq!(failed.status, SessionStatus::Failed);
    assert_eq!(failed.failure_kind, Some(FailureKind::BudgetExceeded));
    assert_eq!(tokens(&failed), [8, 8]);
    assert_eq!(
        failed.executions[0].metadata["usage"],
        json!({"reported": true, "inputTokens": 5, "outputTokens": 3, "totalTokens": 8})
    );
    assert_eq!(
        failed.metadata["loopBudget"],
        json!({"violationKind": "tokensExceeded", "action": "fail"})
    );
    assert_eq!(
        failed.metadata["runEvents"],
        json!([{
            "type": "budget_exceeded", "workflowId": "fixture", "sessionId": "fixture-budget",
            "status": "running", "currentStepId": "c",
            "loopBudgetDiagnostic": "loop budget exceeded: 16 total tokens consumed; maximum is 10",
            "loopBudgetAction": "fail", "loopBudgetConsumedTokens": 16,
            "loopBudgetMaxTotalTokens": 10, "nodeExecutions": 2
        }])
    );

    let warned = run("warn", Some(usage)).await;
    assert_eq!(warned.status, SessionStatus::Completed);
    assert_eq!(tokens(&warned), [8, 8, 8]);
    assert_eq!(warned.metadata["loopBudget"]["action"], "warn");
    assert_eq!(warned.metadata["runEvents"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn unreported_usage_is_unknown_and_never_trips_the_budget() {
    for (usage, recorded) in [
        (None, json!({"reported": false})),
        // Input and output without a total are never summed at the budget.
        (
            Some(json!({"input_tokens": 900, "output_tokens": 900})),
            json!({"reported": true, "inputTokens": 900, "outputTokens": 900}),
        ),
    ] {
        let snapshot = run("fail", usage).await;
        assert_eq!(snapshot.status, SessionStatus::Completed);
        assert_eq!(tokens(&snapshot), [0, 0, 0]);
        assert_eq!(snapshot.executions[0].metadata["usage"], recorded);
        assert!(snapshot.metadata.get("loopBudget").is_none());
        assert!(snapshot.metadata.get("runEvents").is_none());
    }
}
