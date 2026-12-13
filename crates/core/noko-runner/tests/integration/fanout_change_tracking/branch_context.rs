//! Which child runs inherit a tracked branch's capture context.
//!
//! The drivers publish the dispatch directly: admission refuses a declared
//! cross-workflow transition inside a fanout branch, so authored workflows do
//! not reach inheritance today.
use super::*;
use noko_runner::runner::fanout::external::{
    CalleeDefinition, CalleeRequest, CalleeResolutionError, ExternalCalleeResolver,
    WithExternalCallees,
};
use noko_runner::{preflight::ValidatedRun, runner::execution::SequentialRunError};
use noko_session::{CROSS_WORKFLOW_GROUP, NestedInvocationStore};
use noko_workflow::model::WorkflowId;

/// `src` fans out to the `worker` workflow, whose `w1` dispatches `leaf` either
/// as a cross-workflow call or as a nested external fanout.
#[derive(Clone)]
struct Chain {
    workspace: PathBuf,
    cross_workflow: bool,
}

impl StepExecutionDriver for Chain {
    fn fanout_workspace_root(&self) -> Option<&Path> {
        Some(&self.workspace)
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async {
            Ok(StagedStepOutput {
                accepted_output: json!({"items":[{"paths":["docs"]}]}),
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
        let step_id = |id: &str| StepId::new(id).unwrap();
        let workflow = |id: &str| Some(WorkflowId::new(id).unwrap());
        let declaration =
            |value: Value| serde_json::from_value::<FanoutDeclaration>(value).unwrap();
        let (next, fanout) = match step.step.id.as_str() {
            "src" => (
                Some("join"),
                Some(FanoutPublication {
                    declaration: declaration(json!({"groupId":"g", "itemsFrom":"/items",
                        "changeTracking":{"pathsFrom":"/paths"}})),
                    target_step_id: step_id("w1"),
                    external: workflow("worker"),
                    read_only: false,
                    cross_workflow: false,
                }),
            ),
            "w1" => (
                Some("w2"),
                Some(FanoutPublication {
                    declaration: if self.cross_workflow {
                        FanoutDeclaration {
                            group_id: Some(CROSS_WORKFLOW_GROUP.into()),
                            ..Default::default()
                        }
                    } else {
                        declaration(json!({"groupId":"nested", "itemsFrom":"/items"}))
                    },
                    target_step_id: step_id("l1"),
                    external: workflow("leaf"),
                    read_only: false,
                    cross_workflow: self.cross_workflow,
                }),
            ),
            _ => (None, None),
        };
        Ok(StepPublication {
            route: PublishedStepRoute {
                next_step_id: next.map(step_id),
                transition_label: None,
            },
            deliver_accepted_output: false,
            accepted_review: None,
            fanout,
        })
    }
}

struct Resolver {
    driver: Chain,
    catalog: PluginCatalog,
}

fn workflow_of(value: Value) -> WorkflowDefinition {
    WorkflowDefinition::materialize(serde_json::from_value(value).unwrap()).unwrap()
}

impl ExternalCalleeResolver for Resolver {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError> {
        let definition = match request.callee_workflow_id.as_str() {
            "worker" => json!({"id":"worker",
                "nodes":[{"id":"w1","kind":"agent"},{"id":"w2","kind":"agent"}],
                "transitions":[{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]}),
            "leaf" => json!({"id":"leaf", "nodes":[{"id":"l1","kind":"agent"}]}),
            _ => return Err(CalleeResolutionError::Unknown),
        };
        Ok(CalleeDefinition {
            definition: workflow_of(definition),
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
        _: &ValidatedRun,
        _: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        Ok(Arc::new(self.driver.clone()))
    }
}

/// Returns the labels recorded for the branch and whether the leaf attempt
/// received an evidence path.
async fn run_chain(cross_workflow: bool) -> (Vec<String>, bool) {
    let fixture = fixture(json!([]), json!({"pathsFrom":"/paths"}), json!({}));
    let chain = Chain {
        workspace: fixture.driver.workspace.clone(),
        cross_workflow,
    };
    let driver = WithExternalCallees {
        inner: chain.clone(),
        resolver: Arc::new(Resolver {
            driver: chain,
            catalog: PluginCatalog::default(),
        }),
    };
    let definition = workflow_of(json!({"id":"parent",
        "nodes":[{"id":"src","kind":"agent"},{"id":"join","kind":"agent"}],
        "transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"w1",
            "joinStepId":"join","externalWorkflowId":"worker",
            "fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}}]}));
    let store = SqliteStore::from_database(schema::open(&fixture.store_path).unwrap());
    let now = chrono::Utc::now();
    let initial = SessionSnapshot {
        session_id: session(),
        root_session_id: session(),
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
    attempt_proof::create_claimed(&store, &initial, "owner", "parent", &json!({}), "gen1").unwrap();
    let claim = ClaimedStore::bind(&store, &initial, "owner", "gen1").unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let parent = WorkflowRunner::default()
        .run_sequential_claimed_fresh(
            PreflightRequest {
                definition,
                payloads: &payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps: Some(5),
                max_loop_iterations: 0,
                stall_recovery: None,
                supports_live_cross_workflow: false,
            },
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
            initial,
            &SequentialRun {
                store: &store,
                clock: Arc::new(FakeClock::new(now)),
                driver: &driver,
                observers: &[],
                cancel: CancellationToken::new(),
                default_step_timeout_ms: None,
            },
            &store,
            &claim,
        )
        .await
        .map_err(|error: SequentialRunError| error.to_string())
        .unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    let labels = records(&join(&parent)["changeEvidence"])
        .iter()
        .map(|record| record["stepId"].as_str().unwrap().to_owned())
        .collect();
    let worker = store
        .list_by_parent(&session())
        .unwrap()
        .remove(0)
        .reservation
        .child_session_id;
    let leaf = store
        .list_by_parent(&worker)
        .unwrap()
        .remove(0)
        .reservation
        .child_session_id;
    let leaf = SessionStore::load(&store, &leaf).unwrap();
    let received = leaf.executions[0]
        .input_snapshot
        .get("fanoutChangeEvidencePath")
        .is_some();
    (labels, received)
}

#[tokio::test]
async fn cross_workflow_callee_captures_inside_the_callers_branch() {
    let (labels, received) = run_chain(true).await;
    assert_eq!(
        labels,
        [
            "fanout-dispatch",
            "before:w1",
            "after:w1",
            "before:l1",
            "after:l1",
            "before:w2",
            "after:w2"
        ]
    );
    assert!(received);
}

#[tokio::test]
async fn nested_fanout_does_not_inherit_the_branch_context() {
    let (labels, received) = run_chain(false).await;
    assert_eq!(
        labels,
        [
            "fanout-dispatch",
            "before:w1",
            "after:w1",
            "before:w2",
            "after:w2"
        ]
    );
    assert!(!received);
}
