use std::process::Command;

#[test]
fn self_improve_option_contract() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let source = root.join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let registration = run(&[
        "workflow",
        "register",
        source.to_str().unwrap(),
        "--mutable",
    ]);
    assert!(
        registration.status.success(),
        "{}",
        String::from_utf8_lossy(&registration.stderr)
    );
    let digest = "a".repeat(64);
    let cases: Vec<(Vec<&str>, &str)> = vec![
        (vec![], "--source-session-id is required"),
        (
            vec![
                "--source-session-id",
                "missing",
                "--review-session-id",
                "review",
            ],
            "--review-session-id is replaced by the source session's admitted context evidence; omit it",
        ),
        (
            vec!["--source-session-id", "missing", "--dry-run", "--yes"],
            "--dry-run cannot be combined with --yes",
        ),
        (
            vec!["--source-session-id", "missing"],
            "specify --dry-run or --yes",
        ),
        (
            vec!["--source-session-id", "missing", "--yes"],
            "--yes requires --change-set-id, --expected-digest and a non-blank --reason",
        ),
        (
            vec![
                "--source-session-id",
                "missing",
                "--yes",
                "--change-set-id",
                "cs",
                "--expected-digest",
                &digest,
                "--reason",
                "  ",
            ],
            "--yes requires --change-set-id, --expected-digest and a non-blank --reason",
        ),
        (
            vec![
                "--source-session-id",
                "missing",
                "--dry-run",
                "--expected-digest",
                "ABC",
            ],
            "--expected-digest must be 64 lowercase hexadecimal characters",
        ),
        (
            vec!["--source-session-id", "invalid/session", "--dry-run"],
            "invalid --source-session-id",
        ),
    ];
    for (options, message) in cases {
        let mut args = vec!["workflow", "self-improve", "fixture"];
        args.extend(options);
        let output = run(&args);
        assert_eq!(
            output.status.code(),
            Some(2),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(message),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let output = run(&[
        "workflow",
        "self-improve",
        "fixture",
        "--dry-run",
        "--source-session-id",
        "missing",
    ]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("source session not found"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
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
use noko_session::{
    ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution, StoreError,
};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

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
                "local:owner",
                "fixture",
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

#[tokio::test]
async fn self_improve_publishes_and_replays() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let source_dir = root.join("source");
    std::fs::create_dir(&source_dir).unwrap();
    let raw = r#"{"description":"original","id":"fixture","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"},{"id":"proposer","kind":"agent"},{"id":"apply","kind":"plugin","pluginId":"noko/improve-workflow-apply"}],"steps":[{"id":"context","nodeId":"context","transitions":[{"toStepId":"proposer"}]},{"id":"proposer","nodeId":"proposer","transitions":[{"toStepId":"apply"}]},{"id":"apply","nodeId":"apply"}]}"#;
    std::fs::write(source_dir.join("workflow.json"), raw).unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", &root)
            .current_dir(&root)
            .output()
            .unwrap()
    };
    let registered = run(&[
        "workflow",
        "register",
        source_dir.to_str().unwrap(),
        "--mutable",
    ]);
    assert!(
        registered.status.success(),
        "{}",
        String::from_utf8_lossy(&registered.stderr)
    );
    let app = root.join(".noko/nokoapp");
    let home = app.join("workflows");
    let registry = MutableRegistry::with_history_home(
        home.join("temporary-workflows"),
        app.join("tmp"),
        app.clone(),
    );
    let catalog = Catalog::new(root.clone(), home, registry);
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "fixture".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let source = bundle.source_pin.unwrap();
    let document = catalog.open_pinned_definition(&source).unwrap();
    let admission = json!({"version":3,"workflowSource":{"originId":source.origin_id,"mutableRegistryDigest":source.mutable_registry_digest,"definitionRevision":source.definition_revision}});
    let sessions = app.join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&sessions, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&sessions).unwrap(),
    );
    let ctx = json!({"status":"ok","baseRevision":source.definition_revision,"originId":source.origin_id,"definition":document.authored_view().unwrap(),"evidence":[{"id":"failure"}]});
    let proposal = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"replace","path":"/workflow.json/description","value":"improved"}]});
    let session = SessionId::new("session").unwrap();
    let definition = WorkflowDefinition::materialize(document.runtime.workflow.clone())
        .unwrap()
        .with_source_pin(source);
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
    let plugins = noko_server::workflow_ops::local_apply_plugins();
    assert!(
        WorkflowRunner::default()
            .run_sequential(
                preflight,
                &ValidationContext {
                    catalog: &plugins,
                    actions: &[]
                },
                session.clone(),
                &runtime
            )
            .await
            .is_err()
    );
    assert_eq!(store.load(&session).unwrap().status, SessionStatus::Failed);
    drop(store);
    let dry_args = [
        "workflow",
        "self-improve",
        "fixture",
        "--source-session-id",
        "session",
        "--dry-run",
    ];
    let dry = run(&dry_args);
    assert!(
        dry.status.success(),
        "{}",
        String::from_utf8_lossy(&dry.stderr)
    );
    let proposed: Value = serde_json::from_slice(&dry.stdout).unwrap();
    assert_eq!(proposed["status"], "proposed");
    assert_eq!(proposed["replayed"], false);
    let change = proposed["changeSetId"].as_str().unwrap();
    let digest = proposed["expectedDigest"].as_str().unwrap();
    let mismatch = "a".repeat(64);
    let apply = |digest: &str| {
        run(&[
            "workflow",
            "self-improve",
            "fixture",
            "--source-session-id",
            "session",
            "--yes",
            "--change-set-id",
            change,
            "--expected-digest",
            digest,
            "--reason",
            "reviewed",
        ])
    };
    let rejected = apply(&mismatch);
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("expected digest mismatch"));
    let applied = apply(digest);
    assert!(
        applied.status.success(),
        "{}",
        String::from_utf8_lossy(&applied.stderr)
    );
    let receipt: Value = serde_json::from_slice(&applied.stdout).unwrap();
    assert_eq!(receipt["status"], "applied");
    assert_eq!(receipt["replayed"], false);
    let replay = apply(digest);
    assert!(
        replay.status.success(),
        "{}",
        String::from_utf8_lossy(&replay.stderr)
    );
    let replayed: Value = serde_json::from_slice(&replay.stdout).unwrap();
    assert_eq!(replayed["status"], "applied");
    assert_eq!(replayed["replayed"], true);
    assert_eq!(replayed["changeSetId"], receipt["changeSetId"]);
    let dry_again = run(&dry_args);
    assert!(
        dry_again.status.success(),
        "{}",
        String::from_utf8_lossy(&dry_again.stderr)
    );
    let settled: Value = serde_json::from_slice(&dry_again.stdout).unwrap();
    assert_eq!(settled["status"], "applied");
    assert_eq!(settled["replayed"], true);
    assert_eq!(settled["changeSetId"], receipt["changeSetId"]);
}
