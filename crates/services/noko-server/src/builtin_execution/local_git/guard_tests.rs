//! A cancelled commit must not inspect the repository while a git process is
//! not proven stopped.
use super::*;
use noko_adapter::git_commit_host::GitCommitAuthority;
use noko_procrun::ShutdownProof;
use noko_session::{
    ExecutionId, GitAttemptRequest, GitRoute, PluginExecutionIdentity, SessionId, SessionSnapshot,
};
use std::{os::unix::fs::PermissionsExt, process::Command};

struct Deny;

impl GitCommitAuthority for Deny {
    fn recheck_before_mutation(&self, _: &GitAttemptRecord) -> bool {
        false
    }
    fn authorize(
        &self,
        _: &PluginExecutionRequest,
        _: PluginDispatchContext<'_>,
        _: PluginAuthoredContext<'_>,
        _: &GitAttemptRecord,
    ) -> bool {
        false
    }
}

fn git(directory: &Path, arguments: &[&str]) {
    let status = Command::new("git")
        .current_dir(directory)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .args(arguments)
        .output()
        .unwrap()
        .status;
    assert!(status.success(), "git {arguments:?}");
}

/// Finalize a cancelled commit and return its failure text. `unverified` leaves
/// one process with an unproven teardown, as the admitted runner records it.
async fn cancelled_finalize(unverified: bool) -> String {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in ["work", "app"] {
        std::fs::create_dir(root.join(name)).unwrap();
    }
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    let work = root.join("work");
    git(&work, &["init", "--initial-branch=main"]);
    git(&work, &["config", "user.name", "Fixture Author"]);
    git(&work, &["config", "user.email", "fixture@example.invalid"]);
    git(
        &work,
        &["commit", "--allow-empty", "--no-gpg-sign", "-m", "base"],
    );
    let grant = LocalGitGrant::prepare(LocalGitRequest {
        workflow: "gitfixture",
        working_dir: &work,
        app_root: &root.join("app"),
        environment: vec![("PATH".into(), "/usr/bin:/bin".into())],
        allow_push: false,
        allow_local_remotes: false,
        test_hooks: None,
    })
    .await
    .unwrap();
    if unverified {
        grant.live.start();
        grant.live.settle(&ProcessReport {
            result: Ok(RunResult::default()),
            shutdown: ShutdownProof::Unverified,
            owner: None,
        });
    }
    assert_eq!(grant.live.stopped(), !unverified);

    let session = SessionId::new("session").unwrap();
    let snapshot: SessionSnapshot = serde_json::from_value(json!({
        "sessionId": "session", "rootSessionId": "session", "workflowId": "gitfixture",
        "status": "running", "createdAt": "2026-01-01T00:00:00Z",
        "updatedAt": "2026-01-01T00:00:00Z", "executions": [], "messages": [],
        "variables": null, "metadata": null,
    }))
    .unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.join("app")).unwrap(),
    ));
    store
        .create_owned_snapshot(&snapshot, "owner", "gitfixture")
        .unwrap();
    let candidate = CommitGrantCandidate::new(
        "owner".into(),
        "origin".into(),
        "gitfixture".into(),
        grant.repository.clone(),
        grant.common_dir.clone(),
        None,
        MAX_FILES,
        MAX_MESSAGE,
        TIMEOUT,
        |_, _| false,
    )
    .unwrap();
    let port = LocalCommitPort {
        owner: "owner".into(),
        store: store.clone(),
        host: GitCommitHost {
            candidate,
            identity: grant.identity.clone(),
            owner: "owner".into(),
            origin: "origin".into(),
            workflow: "gitfixture".into(),
            repository: grant.repository.clone(),
            common_dir: grant.common_dir.clone(),
            state_root: grant.state_root.clone(),
            reserved: vec![],
            git: grant.git.clone(),
            bridge: grant.bridge.clone(),
            authority: Arc::new(Deny),
        },
        grant,
    };
    let workflow = noko_workflow::model::WorkflowId::new("gitfixture").unwrap();
    let step = noko_workflow::model::StepId::new("commit").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    let identity = PluginExecutionIdentity {
        workflow_execution_id: session.clone(),
        step_execution_id: execution.clone(),
        attempt: 1.try_into().unwrap(),
        predecessors: vec![],
    };
    let context = PluginDispatchContext {
        workflow_id: &workflow,
        step_id: &step,
        execution_identity: Some(&identity),
        fanout_join: None,
    };
    let config = json!({"allowCommit": true, "commitMessageTemplate": "message",
        "committedFilesTemplate": ["a.txt"]});
    let authored = PluginAuthoredContext {
        version: None,
        config: config.as_object(),
    };
    let record = GitAttemptRecord {
        binding: GitAttemptRequest {
            session_id: session,
            execution_id: execution,
            workflow_id: "gitfixture".into(),
            step_id: "commit".into(),
            node_id: "commit".into(),
            route: GitRoute::Commit,
            capability_digest: "a".repeat(64),
        },
        chain_id: "a".repeat(64),
        ordinal: 1,
        predecessors: vec![],
        commit_predecessor: None,
    };
    let cancel = CancellationToken::new();
    cancel.cancel();
    let request = PluginExecutionRequest {
        operation_id: "operation".into(),
        input: json!({}),
        attachments: vec![],
        cancel,
    };
    port.finalize(&request, authored, context, &record)
        .await
        .expect_err("a cancelled commit fails")
        .0
}

#[tokio::test]
async fn an_unverified_process_stops_the_cancelled_commit_inspection() {
    assert_eq!(
        cancelled_finalize(true).await,
        "git commit cancelled, but a git process was not proven stopped; the repository was not \
         inspected"
    );
    assert_eq!(
        cancelled_finalize(false).await,
        "git commit cancelled: refs/heads/main was not updated; no git lock file remains"
    );
}
