//! Run-smoke for Riela workflow bundles with a recording agent backend.
//!
//! Each bundle goes through the CLI composition used by `workflow run`. Agent
//! vendors are replaced after route construction and prompt composition, so no
//! agent CLI or network endpoint is used.
use super::input;
use crate::composition::{
    Composition,
    execution::{
        build::{LocalExecutionConfig, build_with_overrides},
        host_overrides::HostOverrides,
        provider::LocalExecution,
        resolve::WorkflowRef,
    },
    session_store::LocalSessionStore,
};
use noko_graphql::{execution::LaunchControls, registry::WorkflowJsonObject};
use noko_registry::catalog::WorkflowScope;
use noko_runner::{
    dispatch::{AttemptExecutionContext, MonitoredNodeAdapter},
    runner::execution::StepExecutionDriver,
};
use noko_session::{
    AdapterFuture, ExecutionId, NodeOutcome, NodePayload, SessionId, SessionSnapshot, SessionStatus,
};
use noko_workflow::{
    agent_node::{default_backend, payload_node_type},
    model::NodeKind,
    validate::{DefaultValidator, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Recorder(Mutex<BTreeMap<String, Value>>);

impl MonitoredNodeAdapter for Recorder {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0
            .lock()
            .unwrap()
            .insert(ctx.step_envelope.step_id.to_string(), payload.input.clone());
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!({"text":"{}"}),
            })
        })
    }
}

#[derive(Default)]
struct Report {
    agent_steps: usize,
    /// Composed prompts keyed by dispatched step.
    prompts: BTreeMap<String, Value>,
    /// Terminal state of a launch with the same host, or its rejection.
    launch: String,
}

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).unwrap();
        }
    }
}

/// Make `directory` a repository that the git opt-in can admit.
fn git_fixture(directory: &Path) {
    for arguments in [
        &["init", "--quiet", "--initial-branch=main"][..],
        &["config", "user.name", "Fixture Author"],
        &["config", "user.email", "fixture@example.invalid"],
        &["commit", "--quiet", "--allow-empty", "-m", "base"],
    ] {
        let status = std::process::Command::new("git")
            .current_dir(directory)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .args(arguments)
            .status()
            .unwrap();
        assert!(status.success(), "git {arguments:?}");
    }
}

/// The test root is below TMPDIR (a verification run points it at its slice
/// directory), so it can never be, or contain, the real HOME.
pub(super) fn assert_isolated(root: &Path) {
    let root = root.canonicalize().unwrap();
    let base = std::env::temp_dir().canonicalize().unwrap();
    assert!(
        root != base && root.starts_with(&base),
        "{} is not below TMPDIR {}",
        root.display(),
        base.display()
    );
}

/// Install every bundle in an isolated user scope and return its context.
pub(super) fn isolated(root: &Path, bundles: &[PathBuf]) -> Composition {
    use std::os::unix::fs::PermissionsExt;
    assert_isolated(root);
    let home = root.join("home");
    let cwd = root.join("work");
    let app_root = root.join("app");
    for path in [&home, &cwd, &app_root] {
        std::fs::create_dir(path).unwrap();
    }
    std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    for bundle in bundles {
        copy_tree(
            bundle,
            &app_root
                .join("workflows/workflows")
                .join(bundle.file_name().unwrap()),
        );
    }
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        home,
        cwd,
        app_root,
        root.join("noko"),
    );
    let store = LocalSessionStore::open(&ctx).unwrap();
    for bundle in bundles {
        crate::composition::execution::resolve::test_support::register_bundle(&store, bundle);
    }
    ctx
}

async fn smoke(
    ctx: &Composition,
    root: &Path,
    name: &str,
    skip_publication_precheck: bool,
    full_launch: bool,
) -> Result<Report, String> {
    let recorder = Arc::new(Recorder::default());
    let _ = (root, skip_publication_precheck);
    let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
    // The git sweep pass prepares the working directory as a repository.
    let git = ctx.cwd.join(".git").exists();
    let overrides = HostOverrides {
        agent_replacement: Some(recorder.clone()),
        git: crate::composition::execution::git_grant::GitOptIn::operator(git, git),
        skip_publication_precheck,
        ..Default::default()
    };
    let (execution, workflow_name, _) = build_with_overrides(
        ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Registered(name.to_owned()),
            scope: WorkflowScope::Auto,
        },
        &overrides,
    )
    .await
    .map_err(|error| format!("build: {error}"))?;
    let mut report = dispatch_every_agent_step(&execution, &workflow_name, &recorder).await?;
    let mut launch = input();
    launch.workflow_name = workflow_name;
    launch.runtime_variables = WorkflowJsonObject::new(json!({"workflowInput":{}}));
    launch.max_steps = (!full_launch).then_some(1);
    report.launch = match execution.launch(launch, LaunchControls::default()).await {
        Ok(payload) => {
            let snapshot = execution
                .snapshot(&SessionId::new(&payload.session_id).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?
                .ok_or("launched session missing")?;
            let failure = snapshot
                .executions
                .last()
                .and_then(|execution| execution.failure_reason.clone())
                .unwrap_or_default();
            let steps = snapshot
                .executions
                .iter()
                .map(|execution| execution.step_id.as_str())
                .collect::<Vec<_>>()
                .join(",");
            format!("accepted: {:?} {failure} steps={steps}", snapshot.status)
        }
        Err(rejection) => format!("rejected: {}", rejection.message),
    };
    Ok(report)
}

/// Dispatch each agent step once through the launch driver of the workflow.
async fn dispatch_every_agent_step(
    execution: &LocalExecution,
    name: &str,
    recorder: &Recorder,
) -> Result<Report, String> {
    let trusted = execution
        .factory
        .resolve(name, None)
        .map_err(|e| format!("resolve: {}", e.message))?;
    let workflow = DefaultValidator
        .validate_with_payloads(
            trusted.definition,
            &trusted.payloads,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .map_err(|issues| {
            format!(
                "launch validation: {}",
                issues
                    .iter()
                    .map(|issue| format!("{}: {}", issue.path, issue.message))
                    .collect::<Vec<_>>()
                    .join("; ")
            )
        })?;
    execution
        .factory
        .driver(&workflow, &trusted.payloads)
        .map_err(|e| format!("dispatch driver: {}", e.message))?;
    let monitored = execution
        .factory
        .monitored_driver(&workflow, &trusted.payloads)
        .map_err(|e| format!("routes: {}", e.message))?;
    let source = workflow.definition.authored();
    let now = chrono::Utc::now();
    let session = SessionId::new("smoke").map_err(|e| e.to_string())?;
    let mut report = Report::default();
    for step in &workflow.steps {
        let node = source
            .nodes
            .iter()
            .chain(&source.node_registry)
            .find(|node| node.id == step.step.node_id)
            .ok_or("step node missing")?;
        let agent = match &node.kind {
            NodeKind::Agent(_) => true,
            NodeKind::Registry(registry) if registry.plugin.is_none() => {
                trusted.payloads.get(&node.id).and_then(|payload| {
                    payload_node_type(payload, default_backend(&source.defaults))
                }) == Some("agent")
            }
            _ => false,
        };
        if !agent {
            continue;
        }
        report.agent_steps += 1;
        let snapshot = SessionSnapshot {
            session_id: session.clone(),
            root_session_id: session.clone(),
            parent_session_id: None,
            workflow_id: source.id.clone(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: Some(step.step.id.clone()),
            created_at: now,
            updated_at: now,
            executions: Vec::new(),
            messages: Vec::new(),
            variables: json!({"workflowInput":{"subject":"synthetic"}}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        // The synthetic reply may not satisfy the step contract; only the
        // composed prompt reaching the backend is under test.
        let result = monitored
            .execute_and_validate(
                step,
                &snapshot,
                &ExecutionId::new(format!("smoke-{}", report.agent_steps))
                    .map_err(|e| e.to_string())?,
                CancellationToken::new(),
            )
            .await;
        if !recorder
            .0
            .lock()
            .unwrap()
            .contains_key(step.step.id.as_str())
        {
            return Err(format!(
                "step {} did not reach the backend: {}",
                step.step.id,
                result.err().map(|e| e.message).unwrap_or_default()
            ));
        }
    }
    report.prompts = recorder.0.lock().unwrap().clone();
    Ok(report)
}

pub(super) fn bundles(root: &Path) -> Vec<PathBuf> {
    let mut bundles: Vec<_> = std::fs::read_dir(root)
        .unwrap_or_else(|error| panic!("{}: {error}", root.display()))
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.join("workflow.json").is_file())
        .collect();
    bundles.sort();
    bundles
}

#[tokio::test]
async fn riela_compat_bundle_dispatches_every_agent_step() {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/riela-compat/run-smoke");
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let ctx = isolated(&root, &bundles(&source));
    let report = smoke(&ctx, &root, "smoke-flow", false, false)
        .await
        .unwrap();
    assert_eq!((report.agent_steps, report.prompts.len()), (4, 4));
    let prompt = |step: &str| report.prompts[step]["prompt"].as_str().unwrap().to_owned();
    assert_eq!(
        prompt("manage"),
        "You are the manager at manage for synthetic."
    );
    assert_eq!(prompt("close"), "You are the task at close for synthetic.");
    assert_eq!(
        prompt("pick"),
        "Memories {\"node\":[],\"workflow\":[]}; recall ; subject synthetic"
    );
    assert_eq!(prompt("judge"), "Judge judge");
    let system = report.prompts["judge"]["systemPrompt"].as_str().unwrap();
    // As in Riela, the workflow description is substituted without a second pass.
    assert!(
        system.starts_with("Workflow smoke-flow: Synthetic smoke for {{workflowInput.subject}}"),
        "{system}"
    );
    assert!(
        system.contains("Runtime variables are available"),
        "{system}"
    );
    assert!(system.contains("Required output contract"), "{system}");
    assert!(report.launch.starts_with("accepted:"), "{}", report.launch);
}

/// Sweep prepared copies of installed packages; the report lists each result.
#[tokio::test]
#[ignore = "needs bundles under $TMPDIR/package-smoke/workflows"]
async fn installed_riela_packages_run_smoke() {
    // The sweep script stages the bundles under its TMPDIR.
    let base = std::env::temp_dir().join("package-smoke");
    // The stub-callee sweep pass runs callers to the end.
    let full = base.join("full-launch").exists();
    let all = bundles(&base.join("workflows"));
    assert!(!all.is_empty());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let ctx = isolated(&root, &all);
    if base.join("git-opt-in").exists() {
        git_fixture(&ctx.cwd);
    }
    let mut lines = String::new();
    for bundle in &all {
        let name = bundle.file_name().unwrap().to_str().unwrap().to_owned();
        let line = match smoke(&ctx, &root, &name, false, full).await {
            Ok(report) => format!(
                "{name}\tPASS\t{}/{} agent steps\t{}",
                report.prompts.len(),
                report.agent_steps,
                report.launch
            ),
            Err(error) if error.contains("Local publication is not supported") => {
                // Still a failure; the second column only records prompt composition.
                let render = match smoke(&ctx, &root, &name, true, full).await {
                    Ok(report) => format!(
                        "render-only {}/{}",
                        report.prompts.len(),
                        report.agent_steps
                    ),
                    Err(error) => format!("render failed: {error}"),
                };
                format!("{name}\tFAIL\t{render}\t{error}")
            }
            Err(error) => format!("{name}\tFAIL\t-\t{error}"),
        };
        let line = line.replace('\n', " ");
        println!("{line}");
        lines.push_str(&line);
        lines.push('\n');
    }
    std::fs::write(base.join("report.tsv"), lines).unwrap();
}
