//! A cross-workflow caller whose calling step is a container-sandboxed command.
//! The fixture engine cannot start, so the test covers admission and the claimed
//! route; execution and the call itself are covered with container nodes in the
//! CLI composition.
use super::*;
use noko_graphql::execution::ExternalCalleePreflight;
use noko_runner::{
    preflight::ValidatedRun,
    runner::fanout::external::{
        CalleeDefinition, CalleeRequest, CalleeResolutionError, ExternalCalleeResolver,
    },
};
use noko_sqlitex::turso::params;
use noko_workflow::validate::ValidationContext;

pub(super) fn calls(workflow: &ValidatedWorkflow) -> bool {
    workflow.definition.transitions().iter().any(|edge| {
        matches!(
            edge.target,
            noko_workflow::model::TransitionTarget::CrossWorkflow { .. }
        )
    })
}

#[derive(Default)]
struct Callee(PluginCatalog);

impl ExternalCalleeResolver for Callee {
    fn resolve(&self, _: &CalleeRequest<'_>) -> Result<CalleeDefinition, CalleeResolutionError> {
        let authored = serde_json::from_value(json!({"id":"native-callee",
            "nodes":[{"id":"work","kind":"projection"}],
            "steps":[{"id":"work","nodeId":"work"}]}))
        .unwrap();
        Ok(CalleeDefinition {
            definition: WorkflowDefinition::materialize(authored).unwrap(),
            payloads: NodePayloads::new(),
            authority: "fixture".into(),
        })
    }
    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.0,
            actions: &[],
        }
    }
    fn driver(
        &self,
        run: &ValidatedRun,
        _: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        Ok(Arc::new(DispatchDriver {
            workflow: Arc::new(run.workflow.clone()),
            nodes: [(NodeId::new("work").unwrap(), DispatchNode::Projection)].into(),
            monitored: Arc::new(Observations::default()),
            output: Arc::new(FixtureOutput),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(FixtureOutput),
            distributed: None,
        }))
    }
}

struct Preflight;
impl ExternalCalleePreflight for Preflight {
    fn prepare<'a>(
        &'a self,
        _: &'a ExecutionPrincipal,
        _: &'a WorkflowDefinition,
        _: bool,
    ) -> Pin<
        Box<
            dyn Future<Output = Result<Option<Arc<dyn ExternalCalleeResolver>>, ExecutionRejection>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async {
            let resolver: Arc<dyn ExternalCalleeResolver> = Arc::new(Callee::default());
            Ok(Some(resolver))
        })
    }
}

#[tokio::test]
async fn a_sandboxed_command_caller_is_admitted_and_runs_claimed() {
    let root = FixtureRoot::new();
    for name in ["db", "app", "owner-home", "state", "work", "locks"] {
        private_directory(&root.0.join(name));
    }
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.0.join("db")).unwrap(),
    ));
    let seen = Arc::new(Observations::default());
    let factory = Arc::new(NativeDispatchFactory::new(
        Arc::new(BaseFactory(seen.clone())),
        Arc::new(FixtureHost {
            root: root.0.clone(),
            seen: seen.clone(),
        }),
    ));
    let locks = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&root.0.join("locks"), true, None).unwrap(),
            root.0.join("runtime-message-log.sqlite"),
        ),
    );
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock))
            .with_execution_locks(locks)
            .with_local_routes()
            .with_external_callee_preflight(Arc::new(Preflight))
            .with_direct_driver(
                DirectDriverRegistration::new("fixture-direct".into(), seen.clone()).unwrap(),
            ),
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();

    let response = schema.execute(authorized_request("command-call")).await;
    // The engine failure is reported, not an admission refusal.
    assert_code(&response, "EXECUTION_FAILED");
    let id = seen
        .ordinary_sessions
        .lock()
        .unwrap()
        .pop()
        .expect("the claimed agent step ran");
    let identities: Vec<String> = store
        .immediate_transaction(|tx| {
            let backend = |error: String| noko_session::StoreError::Backend(error);
            let mut statement = tx
                .connection()
                .prepare(
                    "SELECT identity FROM workflow_execution_routes \
                     WHERE session_id=?1 ORDER BY rowid",
                )
                .map_err(|error| backend(error.to_string()))?;
            statement
                .query_map(params![id.as_str()], |row| row.get(0))
                .and_then(Iterator::collect)
                .map_err(|error| backend(error.to_string()))
        })
        .unwrap();
    assert_eq!(identities, ["fixture-direct", "noko:dispatch:v1"]);
    assert_eq!(seen.fallback_launches.load(Ordering::SeqCst), 0);
}
