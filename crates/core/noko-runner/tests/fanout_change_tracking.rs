#![cfg(unix)]
//! Fanout `changeTracking` over a real claimed SQLite store with synthetic branches.
use noko_clock::FakeClock;
use noko_runner::{
    dispatch::agent::with_step_input,
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            FanoutPublication, PublishedStepRoute, SequentialRun, StagedStepOutput,
            StepExecutionDriver, StepFailure, StepPublication,
        },
    },
};
use noko_session::{
    ClaimedSessionStore, ExecutionId, FailureKind, NodePayload, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StepExecution, ToolPolicy, ToolPolicyPreset,
};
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
use serde_json::{Value, json};
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

#[path = "fanout_change_tracking/advisory_join.rs"]
mod advisory_join;
#[path = "fanout_change_tracking/branch_context.rs"]
mod branch_context;
#[path = "fanout_change_tracking/capture_paths.rs"]
mod capture_paths;
#[path = "fanout_change_tracking/interrupt.rs"]
mod interrupt;

/// Each item drives its own branch: `writes` creates files and `grow` fills a
/// directory with `count` entries.
struct Driver {
    workspace: PathBuf,
    bind_workspace: bool,
    /// `work` is an advisory step followed by `tail` inside the branch.
    advisory: bool,
    /// `work` is an advisory step and the last one before the join.
    advisory_last: bool,
    items: Value,
    declaration: FanoutDeclaration,
    work: AtomicUsize,
}

impl StepExecutionDriver for Driver {
    fn fanout_workspace_root(&self) -> Option<&Path> {
        self.bind_workspace.then_some(self.workspace.as_path())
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
                "src" => json!({"items": self.items}),
                "work" => {
                    self.work.fetch_add(1, Ordering::SeqCst);
                    let item = &snapshot.variables["fanout"]["item"];
                    for (path, text) in item["writes"].as_object().into_iter().flatten() {
                        let path = self.workspace.join(path);
                        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                        std::fs::write(path, text.as_str().unwrap()).unwrap();
                    }
                    if let Some(directory) = item["grow"].as_str() {
                        let directory = self.workspace.join(directory);
                        std::fs::create_dir_all(&directory).unwrap();
                        for index in 0..600 {
                            std::fs::write(directory.join(format!("e{index}")), "").unwrap();
                        }
                    }
                    if item["fail"] == true {
                        return Err(StepFailure::from("synthetic".to_owned()));
                    }
                    json!({"ok": item["name"]})
                }
                "tail" => json!({"tail": true}),
                "join" => json!({"done": true}),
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
        let source = step.step.id.as_str() == "src";
        let next = match step.step.id.as_str() {
            "work" if self.advisory => Some("tail"),
            "src" | "work" | "tail" => Some("join"),
            _ => None,
        };
        Ok(StepPublication {
            route: PublishedStepRoute {
                next_step_id: next.map(|id| StepId::new(id).unwrap()),
                transition_label: None,
            },
            deliver_accepted_output: matches!(step.step.id.as_str(), "work" | "tail"),
            accepted_review: None,
            fanout: source.then(|| FanoutPublication {
                declaration: self.declaration.clone(),
                target_step_id: StepId::new("work").unwrap(),
                external: None,
                read_only: false,
                cross_workflow: false,
            }),
        })
    }
}

struct Fixture {
    _state: tempfile::TempDir,
    _workspace: tempfile::TempDir,
    store_path: PathBuf,
    driver: Driver,
}

fn fixture(items: Value, tracking: Value, extra: Value) -> Fixture {
    let state = tempfile::tempdir().unwrap();
    std::fs::set_permissions(state.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let mut declaration = json!({"groupId":"g", "itemsFrom":"/items", "changeTracking": tracking});
    declaration
        .as_object_mut()
        .unwrap()
        .extend(extra.as_object().unwrap().clone());
    let root = workspace.path().canonicalize().unwrap();
    Fixture {
        store_path: state.path().canonicalize().unwrap(),
        driver: Driver {
            workspace: root,
            bind_workspace: true,
            advisory: false,
            advisory_last: false,
            items,
            declaration: serde_json::from_value(declaration).unwrap(),
            work: AtomicUsize::new(0),
        },
        _state: state,
        _workspace: workspace,
    }
}

fn definition() -> WorkflowDefinition {
    WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"demo",
            "nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"agent"}],
            "transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work",
                "joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}}]
        }))
        .unwrap(),
    )
    .unwrap()
}

/// `src` fans out to an advisory `work`, then `tail`, then `join`.
fn advisory_definition() -> WorkflowDefinition {
    WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"demo",
            "nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},
                {"id":"tail","kind":"agent"},{"id":"join","kind":"agent"}],
            "steps":[{"id":"src","nodeId":"src"},{"id":"work","nodeId":"work","failurePolicy":"advisory"},
                {"id":"tail","nodeId":"tail"},{"id":"join","nodeId":"join"}],
            "transitions":[
                {"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work",
                    "joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}},
                {"fromStepId":"work","target":{"kind":"local","toStepId":"tail"}},
                {"fromStepId":"tail","target":{"kind":"local","toStepId":"join"}}
            ]
        }))
        .unwrap(),
    )
    .unwrap()
}

/// `src` fans out to an advisory `work` that routes straight to `join`.
fn advisory_last_definition() -> WorkflowDefinition {
    let mut source = serde_json::to_value(definition().authored()).unwrap();
    source["steps"] = json!([{"id":"src","nodeId":"src"},
        {"id":"work","nodeId":"work","failurePolicy":"advisory"},{"id":"join","nodeId":"join"}]);
    source["transitions"]
        .as_array_mut()
        .unwrap()
        .push(json!({"fromStepId":"work","target":{"kind":"local","toStepId":"join"}}));
    WorkflowDefinition::materialize(serde_json::from_value(source).unwrap()).unwrap()
}

fn session() -> SessionId {
    SessionId::new("parent").unwrap()
}

/// Run a fresh parent, or resume it under a new claim generation. `interrupt`
/// fails the join publication once.
async fn run(
    fixture: &Fixture,
    resume: bool,
    interrupt: bool,
) -> (SqliteStore, Result<SessionSnapshot, String>) {
    let definition = if fixture.driver.advisory_last {
        advisory_last_definition()
    } else if fixture.driver.advisory {
        advisory_definition()
    } else {
        definition()
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: definition.clone(),
        payloads: &payloads,
        fresh: !resume,
        resume,
        rerun: false,
        max_steps: Some(5),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let store = SqliteStore::from_database(schema::open(&fixture.store_path).unwrap());
    let now = chrono::Utc::now();
    let clock = Arc::new(FakeClock::new(now));
    let result = {
        let initial = if resume {
            let staged = store.load(&session()).unwrap();
            store
                .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &session()))
                .unwrap();
            attempt_proof::claim(&store, &staged, "owner", "demo", Some(&json!({})), "gen2")
                .unwrap();
            staged
        } else {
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
            attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "gen1")
                .unwrap();
            initial
        };
        let generation = if resume { "gen2" } else { "gen1" };
        let claim = ClaimedStore::bind(&store, &initial, "owner", generation).unwrap();
        let claim: Box<dyn ClaimedSessionStore + '_> = if interrupt {
            Box::new(interrupt::Interrupt(claim))
        } else {
            Box::new(claim)
        };
        let runtime = SequentialRun {
            store: &store,
            clock,
            driver: &fixture.driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let runner = WorkflowRunner::default();
        if resume {
            runner
                .run_sequential_claimed(
                    request,
                    &validation,
                    session(),
                    &runtime,
                    &store,
                    claim.as_ref(),
                )
                .await
        } else {
            runner
                .run_sequential_claimed_fresh(
                    request,
                    &validation,
                    initial,
                    &runtime,
                    &store,
                    claim.as_ref(),
                )
                .await
        }
        .map_err(|error| error.to_string())
    };
    (store, result)
}

fn join(snapshot: &SessionSnapshot) -> &Value {
    &snapshot.messages[0].payload["fanoutJoin"]
}

fn readback(store: &SqliteStore, snapshot: &SessionSnapshot) -> Value {
    store
        .read_local_fanout_join(
            &snapshot.workflow_id,
            &session(),
            &snapshot.executions[0].execution_id,
            "g",
            &StepId::new("join").unwrap(),
        )
        .unwrap()
        .unwrap()
}

fn records(evidence: &Value) -> Vec<Value> {
    evidence["artifactPaths"]
        .as_array()
        .unwrap()
        .iter()
        .map(|path| {
            serde_json::from_slice(&std::fs::read(path.as_str().unwrap()).unwrap()).unwrap()
        })
        .collect()
}

fn two_branches() -> Value {
    json!([
        {"name":"a", "deps":[], "paths":["a"], "writes":{"a/file":"from-a"}},
        {"name":"b", "deps":[], "paths":["b", "a"], "writes":{"b/file":"from-b", "a/file":"from-b"}}
    ])
}

#[tokio::test]
async fn join_delivers_change_evidence_from_node_boundary_snapshots() {
    let fixture = fixture(two_branches(), json!({"pathsFrom":"/paths"}), json!({}));
    let (store, result) = run(&fixture, false, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    let join = join(&parent);
    assert_eq!(&readback(&store, &parent), join);
    let evidence = &join["changeEvidence"];
    assert_eq!(evidence["complete"], true, "{evidence}");
    assert_eq!(evidence["hasDrift"], true);
    assert_eq!(evidence["requiresSemanticReview"], true);
    assert_eq!(evidence["observationBoundary"], "workflow-node");
    assert_eq!(evidence["captureFailures"], json!([]));
    assert_eq!(evidence["reduceFailures"], json!([]));
    assert!(Path::new(evidence["observationsPath"].as_str().unwrap()).is_file());
    // The sibling overwrote the first branch's file after its last snapshot.
    assert!(
        evidence["observations"]
            .as_array()
            .unwrap()
            .iter()
            .any(|o| o["branchId"] == "0"
                && o["path"] == "a/file"
                && o["reasons"] == json!(["entry-added", "content-or-mode-drift"])),
        "{evidence}"
    );
    let records = records(evidence);
    let labels: Vec<_> = records
        .iter()
        .map(|r| {
            (
                r["branchId"].as_str().unwrap(),
                r["stepId"].as_str().unwrap(),
            )
        })
        .collect();
    assert_eq!(
        labels,
        [
            ("0", "fanout-dispatch"),
            ("0", "before:work"),
            ("0", "after:work"),
            ("1", "fanout-dispatch"),
            ("1", "before:work"),
            ("1", "after:work"),
        ]
    );
    assert!(records[2]["files"]["a/file"]["contentBase64"].is_string());

    // The branch step received its latest pre-node record as a runtime variable.
    let wave = noko_session::NestedInvocationStore::list_by_parent(&store, &session()).unwrap();
    for entry in wave {
        let child = store.load(&entry.reservation.child_session_id).unwrap();
        let path = child.executions[0].input_snapshot["fanoutChangeEvidencePath"]
            .as_str()
            .unwrap()
            .to_owned();
        assert!(Path::new(&path).is_file());
        let payload = with_step_input(
            &NodePayload {
                input: json!({}),
                tool_policy: ToolPolicy {
                    preset: ToolPolicyPreset::Default,
                },
            },
            &child,
            &StepId::new("work").unwrap(),
        );
        assert_eq!(
            payload.input["stepInput"]["requestVariables"]["fanoutChangeEvidencePath"],
            path
        );
    }
}

#[tokio::test]
async fn zero_inline_limit_truncates_every_observation() {
    let fixture = fixture(
        two_branches(),
        json!({"pathsFrom":"/paths", "observationInlineLimit":0}),
        json!({}),
    );
    let parent = run(&fixture, false, false).await.1.unwrap();
    let evidence = &join(&parent)["changeEvidence"];
    assert_eq!(evidence["observations"], json!([]));
    assert_eq!(evidence["observationsTruncated"], true);
    assert!(evidence["observationCount"].as_u64().unwrap() > 0);
}

#[tokio::test]
async fn tracking_without_a_host_workspace_refuses_before_any_branch() {
    let mut fixture = fixture(two_branches(), json!({"pathsFrom":"/paths"}), json!({}));
    fixture.driver.bind_workspace = false;
    let parent = run(&fixture, false, false).await.1.unwrap();
    assert_eq!(parent.status, SessionStatus::Failed);
    assert_eq!(parent.failure_kind, Some(FailureKind::FanoutDispatchFailed));
    let reason = parent.executions[0].failure_reason.as_deref().unwrap();
    assert!(
        reason.contains("fanout changeTracking requires a host-bound fanoutWorkspaceRoot"),
        "{reason}"
    );
    assert_eq!(fixture.driver.work.load(Ordering::SeqCst), 0);
    assert!(parent.messages.is_empty());
}

#[tokio::test]
async fn preflight_rejections_start_no_branch() {
    for (item, expected) in [
        (
            json!({"name":"a", "paths":"a"}),
            "invalid_output: fanout changeTracking.pathsFrom must resolve to an array",
        ),
        (
            json!({"name":"a", "paths":["../outside"]}),
            "policy_blocked: unsafe fanout change tracking path [branch=0 phase=fanout-dispatch",
        ),
    ] {
        let fixture = fixture(json!([item]), json!({"pathsFrom":"/paths"}), json!({}));
        let parent = run(&fixture, false, false).await.1.unwrap();
        assert_eq!(parent.status, SessionStatus::Failed);
        let reason = parent.executions[0].failure_reason.as_deref().unwrap();
        assert!(
            reason.starts_with("fanout 'g' dispatch failed: fanout dispatch preflight failed: "),
            "{reason}"
        );
        assert!(reason.contains(expected), "{reason}");
        assert_eq!(fixture.driver.work.load(Ordering::SeqCst), 0);
    }
}

#[tokio::test]
async fn capture_limit_fails_its_branch_and_keeps_sibling_evidence() {
    let fixture = fixture(
        json!([
            {"name":"grow", "paths":["tools"], "grow":"tools"},
            {"name":"ok", "paths":["docs"], "writes":{"docs/readme":"x"}}
        ]),
        json!({"pathsFrom":"/paths"}),
        json!({"failurePolicy":"collect-partial"}),
    );
    let (store, result) = run(&fixture, false, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    let join = join(&parent);
    assert_eq!(&readback(&store, &parent), join);
    assert_eq!(join["failedBranches"][0]["failureKind"], "policyBlocked");
    assert_eq!(join["branches"][0]["output"], json!({"ok":"ok"}));
    let evidence = &join["changeEvidence"];
    let failure = &evidence["captureFailures"][0];
    assert_eq!(failure["branchId"], "0");
    assert_eq!(failure["node"], "work");
    assert_eq!(failure["phase"], "after-node");
    assert_eq!(failure["root"], "tools");
    assert_eq!(failure["observed"], 513);
    assert_eq!(failure["limit"], 512);
    assert_eq!(evidence["complete"], false);
    assert_eq!(evidence["reduceFailures"][0]["phase"], "reduce");
}

#[tokio::test]
async fn incomplete_reduction_fails_a_fail_fast_join_with_completed_branches() {
    // Only the sibling's later growth breaks the first branch's selection.
    let fixture = fixture(
        json!([
            {"name":"first", "paths":["tools"]},
            {"name":"second", "paths":["docs"], "grow":"tools"}
        ]),
        json!({"pathsFrom":"/paths"}),
        json!({}),
    );
    let (store, result) = run(&fixture, false, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Failed);
    assert_eq!(parent.failure_kind, Some(FailureKind::FanoutDispatchFailed));
    let reason = parent.executions[0].failure_reason.as_deref().unwrap();
    assert!(
        reason.contains(
            "fanout change evidence reduction failed: fanout snapshot exceeds 512 entries [branch=0"
        ),
        "{reason}"
    );
    assert_eq!(join(&parent)["changeEvidence"]["complete"], false);
    assert_eq!(&readback(&store, &parent), join(&parent));
}

#[tokio::test]
async fn empty_wave_creates_no_evidence_directory() {
    let fixture = fixture(json!([]), json!({"pathsFrom":"/paths"}), json!({}));
    let parent = run(&fixture, false, false).await.1.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    assert!(!fixture.driver.workspace.join("tmp").exists());
}

#[tokio::test]
async fn later_dependency_branches_get_their_own_baseline() {
    let fixture = fixture(
        json!([
            {"name":"a", "deps":[], "paths":["shared"], "writes":{"shared/a":"1"}},
            {"name":"b", "deps":["a"], "paths":["shared"], "writes":{"shared/b":"2"}}
        ]),
        json!({"pathsFrom":"/paths"}),
        json!({"dependencies":{"branchIdFrom":"/name", "dependsOnFrom":"/deps"}}),
    );
    let parent = run(&fixture, false, false).await.1.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    let records = records(&join(&parent)["changeEvidence"]);
    let baseline = records
        .iter()
        .find(|r| r["branchId"] == "b" && r["stepId"] == "fanout-dispatch")
        .unwrap();
    // Taken after the dependency wrote its file and before this branch ran.
    assert!(baseline["files"]["shared/a"].is_object());
    assert!(baseline["files"]["shared/b"].is_null());
}

#[tokio::test]
async fn resumed_join_publication_reduces_the_durable_records() {
    let fixture = fixture(two_branches(), json!({"pathsFrom":"/paths"}), json!({}));
    let (store, result) = run(&fixture, false, true).await;
    let error = result.unwrap_err();
    assert!(error.contains("injected publication failure"), "{error}");
    drop(store);
    let (store, result) = run(&fixture, true, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    assert_eq!(fixture.driver.work.load(Ordering::SeqCst), 2);
    let evidence = &join(&parent)["changeEvidence"];
    assert_eq!(evidence["artifactPaths"].as_array().unwrap().len(), 6);
    assert_eq!(&readback(&store, &parent), join(&parent));
}
