//! Opted-in commit and push against a temporary repository and a local bare remote.
#![cfg(unix)]
use super::*;
use crate::composition::execution::{
    build::{LocalExecutionConfig, build_with_overrides},
    git_grant::GitOptIn,
    host_overrides::HostOverrides,
    resolve::WorkflowRef,
};
use noko_registry::catalog::WorkflowScope;
use noko_session::{SessionId, SessionSnapshot, SessionStatus};
use std::{os::unix::fs::PermissionsExt, path::Path};

#[path = "../../../../tests/support_git/mod.rs"]
mod support;
use support::{Repository, git, workflow};

/// One launch of `definition` against the fixture repository.
struct Launch<'a> {
    definition: String,
    /// Replaces the agent backend, for workflows with agent nodes.
    agent: Option<std::sync::Arc<dyn noko_runner::dispatch::MonitoredNodeAdapter>>,
    env: &'a [(&'a str, &'a str)],
    test_hooks: Option<&'static Path>,
}

async fn launch(
    root: &Path,
    repository: &Repository,
    request: Launch<'_>,
) -> Result<SessionSnapshot, String> {
    for name in ["home", "app", "flow"] {
        std::fs::create_dir_all(root.join(name)).unwrap();
    }
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(root.join("flow/workflow.json"), request.definition).unwrap();
    let mut env =
        crate::composition::execution::resolve::test_support::isolated_config_env(root, "");
    env.insert("PATH".into(), "/usr/bin:/bin".into());
    for (key, value) in request.env {
        env.insert((*key).into(), (*value).into());
    }
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        root.join("home"),
        repository.work.clone(),
        root.join("app"),
        root.join("noko"),
    );
    let store = LocalSessionStore::open(&ctx).unwrap();
    if let Ok(entries) = std::fs::read_dir(root.join("app/workflows/workflows")) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.join("workflow.json").is_file() {
                crate::composition::execution::resolve::test_support::register_bundle(
                    &store, &path,
                );
            }
        }
    }
    let wf_id = crate::composition::execution::resolve::test_support::register_bundle(
        &store,
        &root.join("flow"),
    );
    let (execution, name, _) = build_with_overrides(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: repository.work.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Registered(wf_id),
            scope: WorkflowScope::Auto,
        },
        &HostOverrides {
            agent_replacement: request.agent,
            git: GitOptIn {
                commit: true,
                push: true,
                allow_local_remotes: true,
                test_hooks: request.test_hooks,
            },
            ..Default::default()
        },
    )
    .await
    .map_err(|error| error.to_string())?;
    let mut launch = input();
    launch.workflow_name = name;
    let (started, session) = tokio::sync::oneshot::channel();
    let outcome = execution
        .launch(
            launch,
            LaunchControls {
                session_started: Some(started),
                ..Default::default()
            },
        )
        .await;
    let session = session
        .await
        .map_err(|_| outcome.map_or_else(|rejection| rejection.message, |_| "no session".into()))?;
    Ok(execution
        .snapshot(&SessionId::new(session).unwrap())
        .unwrap()
        .unwrap())
}

/// Run `compose -> commit -> push`.
async fn commit_and_push(
    root: &Path,
    repository: &Repository,
    env: &[(&str, &str)],
) -> Result<SessionStatus, String> {
    let snapshot = launch(
        root,
        repository,
        Launch {
            definition: workflow(true, true),
            agent: None,
            env,
            test_hooks: None,
        },
    )
    .await?;
    if snapshot.status == SessionStatus::Completed {
        let output = snapshot
            .executions
            .last()
            .and_then(|step| step.accepted_output.clone())
            .unwrap();
        assert_eq!(output["git"]["operation"], "push", "{output}");
        assert_eq!(output["git"]["status"], "pushed", "{output}");
        assert_eq!(output["git"]["pushedRemote"], "origin", "{output}");
        assert_eq!(output["git"]["pushedBranch"], "main", "{output}");
        assert_eq!(
            output["git"]["commitHash"],
            git(&repository.work, &["rev-parse", "HEAD"]),
        );
    }
    Ok(snapshot.status)
}

#[tokio::test]
async fn opted_in_push_fast_forwards_the_local_bare_remote() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    let status = commit_and_push(&root, &repository, &[]).await.unwrap();
    assert_eq!(status, SessionStatus::Completed);
    assert_eq!(
        git(&repository.remote, &["rev-parse", "main"]),
        git(&repository.work, &["rev-parse", "HEAD"])
    );
}

#[tokio::test]
async fn push_never_forces_over_a_diverged_remote() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    // Another clone advances the remote first.
    let other = root.join("other");
    git(
        &root,
        &["clone", repository.remote.to_str().unwrap(), "other"],
    );
    std::fs::write(other.join("theirs.txt"), "theirs\n").unwrap();
    git(&other, &["add", "theirs.txt"]);
    git(
        &other,
        &[
            "-c",
            "user.name=Other",
            "-c",
            "user.email=other@example.invalid",
            "commit",
            "-m",
            "theirs",
        ],
    );
    git(&other, &["push"]);
    let theirs = git(&repository.remote, &["rev-parse", "main"]);
    let base = git(&repository.work, &["rev-parse", "HEAD"]);
    let result = commit_and_push(&root, &repository, &[]).await;
    assert_ne!(result.as_ref().ok(), Some(&SessionStatus::Completed));
    // The run reached the push: the commit exists locally, but was not sent.
    assert_eq!(git(&repository.work, &["rev-parse", "HEAD^"]), base);
    assert_eq!(git(&repository.remote, &["rev-parse", "main"]), theirs);
}

/// Global config supplies the transport rewrite and nothing else: the commit
/// keeps the repository identity and global hooks and push defaults do not run.
#[tokio::test]
async fn push_takes_only_transport_settings_from_global_config() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    git(
        &repository.work,
        &["tag", "-a", "-m", "local", "local-tag", "HEAD", "--no-sign"],
    );
    // The remote is reachable only through the global rewrite.
    git(
        &repository.work,
        &["remote", "set-url", "origin", "fixture:remote.git"],
    );
    let hooks = root.join("global-hooks");
    std::fs::create_dir(&hooks).unwrap();
    std::fs::write(hooks.join("pre-push"), "#!/bin/sh\nexit 1\n").unwrap();
    std::fs::set_permissions(
        hooks.join("pre-push"),
        std::fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    let home = root.join("home");
    std::fs::create_dir(&home).unwrap();
    std::fs::write(
        home.join(".gitconfig"),
        format!(
            "[user]\n\tname = Global Person\n\temail = global@example.invalid\n\
             [core]\n\thooksPath = {}\n[push]\n\tfollowTags = true\n\
             [url \"{}/\"]\n\tinsteadOf = fixture:\n",
            hooks.display(),
            root.display()
        ),
    )
    .unwrap();
    let status = commit_and_push(&root, &repository, &[("HOME", home.to_str().unwrap())])
        .await
        .unwrap();
    assert_eq!(status, SessionStatus::Completed);
    assert_eq!(
        git(
            &repository.remote,
            &["log", "-1", "--format=%an|%ae|%cn|%ce", "main"]
        ),
        "Fixture Author|fixture@example.invalid|Fixture Author|fixture@example.invalid"
    );
    assert_eq!(git(&repository.remote, &["tag", "--list"]), "");
}

/// An HTTPS push without an admitted credential helper is refused before the
/// remote is contacted, and the session says why.
#[tokio::test]
async fn an_https_push_with_an_unusable_credential_helper_is_refused() {
    // The empty helper discards Apple git's bundled keychain helper.
    for (config, reason) in [
        (
            "[credential]\n\thelper =\n\thelper = \"!echo synthetic-secret\"\n",
            "credential helper (a shell command): shell command helpers are not run",
        ),
        (
            "[credential]\n\thelper =\n",
            "an HTTPS push requires a trusted credential helper",
        ),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let repository = Repository::new(&root, true);
        git(
            &repository.work,
            &[
                "remote",
                "set-url",
                "origin",
                "https://example.invalid/r.git",
            ],
        );
        let home = root.join("home");
        std::fs::create_dir(&home).unwrap();
        std::fs::write(home.join(".gitconfig"), config).unwrap();
        let snapshot = launch(
            &root,
            &repository,
            Launch {
                definition: workflow(true, true),
                agent: None,
                env: &[("HOME", home.to_str().unwrap())],
                test_hooks: None,
            },
        )
        .await
        .unwrap();
        assert_eq!(snapshot.status, SessionStatus::Failed);
        let execution = snapshot.executions.last().unwrap();
        assert_eq!(execution.step_id.as_str(), "push");
        let failure = execution.failure_reason.as_deref().unwrap();
        assert!(failure.contains("git push refused"), "{failure}");
        assert!(failure.contains(reason), "{failure}");
        assert!(!failure.contains("synthetic-secret"), "{failure}");
        assert_eq!(execution.accepted_output, None);
    }
}

#[path = "git_timeout.rs"]
mod timeout;

/// `hand -> (call callee) -> compose -> commit -> push`; the call makes the
/// whole run a claimed one.
fn calling_workflow() -> String {
    let compose = |id: &str| {
        serde_json::json!({"id":id, "kind":"plugin", "pluginId":"noko/json-compose",
            "version":"1", "config":{"payload":{"commitMessage":"fixture commit",
            "committedFiles":["a.txt"]}}})
    };
    serde_json::json!({"id":"gitfixture",
        "nodes":[compose("hand"), compose("compose"),
            {"id":"commit", "kind":"plugin", "pluginId":"noko/git-commit", "version":"1",
                "config":{"allowCommit":true,
                    "commitMessageTemplate":"{{inbox.latest.output.payload.commitMessage}}",
                    "committedFilesTemplate":"{{inbox.latest.output.payload.committedFiles}}"}},
            {"id":"push", "kind":"plugin", "pluginId":"noko/git-push", "version":"1",
                "config":{"allowPush":true,
                    "expectedCommitHashTemplate":"{{inbox.latest.output.payload.git.commitHash}}"}}],
        "steps":[
            {"id":"hand", "nodeId":"hand", "transitions":[
                {"toWorkflowId":"gitcallee", "toStepId":"work", "resumeStepId":"compose"}]},
            {"id":"compose", "nodeId":"compose", "transitions":[{"toStepId":"commit"}]},
            {"id":"commit", "nodeId":"commit", "transitions":[{"toStepId":"push"}]},
            {"id":"push", "nodeId":"push"}]})
    .to_string()
}

fn install_callee(root: &Path, definition: serde_json::Value) {
    let mut directory = root.to_owned();
    for part in "app/workflows/workflows/gitcallee".split('/') {
        directory.push(part);
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(directory.join("workflow.json"), definition.to_string()).unwrap();
}

async fn run_calling(root: &Path, repository: &Repository) -> SessionSnapshot {
    launch(
        root,
        repository,
        Launch {
            definition: calling_workflow(),
            agent: None,
            env: &[],
            test_hooks: None,
        },
    )
    .await
    .unwrap()
}

#[tokio::test]
async fn a_claimed_caller_commits_and_pushes() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    install_callee(
        &root,
        serde_json::json!({"id":"gitcallee",
            "nodes":[{"id":"work", "kind":"plugin", "pluginId":"noko/json-compose",
                "version":"1", "config":{"payload":{"done":true}}}],
            "steps":[{"id":"work", "nodeId":"work"}]}),
    );
    let snapshot = run_calling(&root, &repository).await;
    assert_eq!(snapshot.status, SessionStatus::Completed, "{snapshot:?}");
    let pushed = snapshot.executions.last().unwrap();
    assert_eq!(
        pushed.accepted_output.as_ref().unwrap()["git"]["status"],
        "pushed"
    );
    assert_eq!(
        git(&repository.remote, &["rev-parse", "main"]),
        git(&repository.work, &["rev-parse", "HEAD"])
    );
}

/// The ratified grant rules still hold for a claimed run: a diverged remote is
/// never forced.
#[tokio::test]
async fn a_claimed_caller_never_forces_a_diverged_remote() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repository = Repository::new(&root, true);
    install_callee(
        &root,
        serde_json::json!({"id":"gitcallee",
            "nodes":[{"id":"work", "kind":"plugin", "pluginId":"noko/json-compose",
                "version":"1", "config":{"payload":{"done":true}}}],
            "steps":[{"id":"work", "nodeId":"work"}]}),
    );
    let other = root.join("other");
    git(
        &root,
        &["clone", repository.remote.to_str().unwrap(), "other"],
    );
    std::fs::write(other.join("theirs.txt"), "theirs\n").unwrap();
    git(&other, &["add", "theirs.txt"]);
    git(
        &other,
        &[
            "-c",
            "user.name=Other",
            "-c",
            "user.email=other@example.invalid",
            "commit",
            "-m",
            "theirs",
        ],
    );
    git(&other, &["push"]);
    let theirs = git(&repository.remote, &["rev-parse", "main"]);
    let snapshot = run_calling(&root, &repository).await;
    assert_ne!(snapshot.status, SessionStatus::Completed);
    assert_eq!(git(&repository.remote, &["rev-parse", "main"]), theirs);
}
