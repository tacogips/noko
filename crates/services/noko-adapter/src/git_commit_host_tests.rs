use super::*;
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_sandbox::AdmissionPool;
use noko_session::{ExecutionId, GitAttemptRequest, PluginExecutionIdentity, SessionId};
use noko_workflow::model::{StepId, WorkflowId};
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// `recheck` is the answer to the pre-mutation recheck (false = claim fenced).
struct Authority {
    recheck: bool,
}
impl GitCommitAuthority for Authority {
    fn recheck_before_mutation(&self, _: &GitAttemptRecord) -> bool {
        self.recheck
    }
    fn authorize(
        &self,
        _: &PluginExecutionRequest,
        _: PluginDispatchContext<'_>,
        _: PluginAuthoredContext<'_>,
        _: &GitAttemptRecord,
    ) -> bool {
        true
    }
}
struct Fake {
    top: PathBuf,
    calls: AtomicUsize,
    diff: AtomicUsize,
    token: std::sync::Mutex<Option<String>>,
}
impl ProcessRunner for Fake {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async { Err(ProcrunError::Cancelled) })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            let git = self.top.join(".git");
            let last = spec.args.last().map(String::as_str).unwrap_or("");
            let args = &spec.args;
            let has = |needle: &str| args.iter().any(|a| a == needle);
            let mut output = RunResult::default();
            if has("rev-parse") && has("--show-object-format") {
                output.stdout = format!(
                    "{}\n{}\n{}\n{}\n{}\nsha1\n",
                    self.top.display(),
                    git.display(),
                    git.display(),
                    git.join("objects").display(),
                    git.join("index").display()
                )
                .into_bytes();
            } else if has("symbolic-ref") {
                if last == "HEAD" {
                    output.stdout = b"refs/heads/main\n".to_vec();
                } else {
                    output.exit_code = 1;
                }
            } else if has("config") {
                output.stdout = if has("core.filemode") {
                    b"true\n".to_vec()
                } else {
                    b"false\n".to_vec()
                };
            } else if has("rev-parse") {
                let value = if last == "--shared-index-path" {
                    String::new()
                } else if last == "HEAD^{tree}" {
                    "b".repeat(40)
                } else if last.ends_with("^{tree}") {
                    "d".repeat(40)
                } else if last.ends_with("^@") || last == "HEAD^{commit}" {
                    "a".repeat(40)
                } else if self.token.lock().unwrap().is_some() {
                    "e".repeat(40)
                } else {
                    "a".repeat(40)
                };
                output.stdout = format!("{value}\n").into_bytes();
            } else if has("diff") {
                if self.diff.fetch_add(1, Ordering::SeqCst) > 0 {
                    output.stdout = b"file\0".to_vec();
                }
            } else if has("check-attr") {
                output.stdout = b"file\0filter\0unspecified\0".to_vec();
            } else if has("hash-object") {
                output.stdout = format!("{}\n", "c".repeat(40)).into_bytes();
            } else if has("update-index") {
                let path = &spec
                    .env
                    .iter()
                    .find(|(k, _)| k == "GIT_INDEX_FILE")
                    .unwrap()
                    .1;
                std::fs::write(path, b"prepared index").unwrap();
            } else if has("write-tree") {
                output.stdout = format!("{}\n", "d".repeat(40)).into_bytes();
            } else if has("commit-tree") {
                output.stdout = format!("{}\n", "e".repeat(40)).into_bytes();
            } else if has("cat-file") {
                output.stdout = b"commit\n".to_vec();
            } else if has("update-ref") {
                let token = args
                    .iter()
                    .find_map(|a| a.strip_prefix("noko-finalization:"))
                    .unwrap();
                *self.token.lock().unwrap() = Some(token.to_owned());
            } else if has("log") {
                if let Some(token) = self.token.lock().unwrap().as_ref() {
                    output.stdout =
                        format!("{}\0noko-finalization:{token}\0", "e".repeat(40)).into_bytes();
                }
            } else if !(has("ls-files") || has("diff-index")) {
                panic!("unexpected command {args:?}");
            }
            let result = Ok(output);
            ProcessReport {
                result,
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
#[tokio::test]
async fn synthetic_port_reaches_discovery_and_rejects_forgery() {
    scenario(true).await;
}

#[tokio::test]
async fn a_claim_fenced_between_authorization_and_mutation_mutates_nothing() {
    scenario(false).await;
}

async fn scenario(recheck: bool) {
    let base = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap()
        .join("target")
        .join(format!("git-port-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&base).unwrap();
    let top = base.join("work");
    let common = top.join(".git");
    std::fs::create_dir_all(common.join("objects/info")).unwrap();
    std::fs::create_dir_all(common.join("info")).unwrap();
    std::fs::create_dir_all(common.join("refs/heads")).unwrap();
    std::fs::write(common.join("HEAD"), "ref: refs/heads/main\n").unwrap();
    std::fs::write(common.join("index"), "index").unwrap();
    std::fs::write(top.join("file"), "content").unwrap();
    std::fs::write(
        common.join("config"),
        "[core]\nrepositoryformatversion=0\nbare=false\n",
    )
    .unwrap();
    let executable = base.join("fake-git");
    std::fs::write(&executable, "fixture").unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    let fake = Arc::new(Fake {
        top: top.clone(),
        calls: AtomicUsize::new(0),
        diff: AtomicUsize::new(0),
        token: std::sync::Mutex::new(None),
    });
    let candidate = CommitGrantCandidate::new(
        "owner".into(),
        "origin".into(),
        "flow".into(),
        top.clone(),
        common.clone(),
        None,
        4,
        100,
        Duration::from_secs(30),
        |_, _| false,
    )
    .unwrap();
    let host = GitCommitHost {
        identity: candidate.identity("Example", 1_700_000_000).unwrap(),
        candidate,
        owner: "owner".into(),
        origin: "origin".into(),
        workflow: "flow".into(),
        repository: top,
        common_dir: common,
        state_root: base.join("state"),
        reserved: vec![],
        git: TrustedGitExecutable::admit(&executable).unwrap(),
        bridge: Arc::new(GitProcessBridge {
            pool: Arc::new(
                AdmissionPool::new(
                    &base.join("pool"),
                    1,
                    Duration::from_secs(2),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            runner: fake.clone(),
            weight: 1,
            operations: Arc::new(tokio::sync::Semaphore::new(1)),
        }),
        authority: Arc::new(Authority { recheck }),
    };
    let workflow = WorkflowId::new("flow").unwrap();
    let step = StepId::new("step").unwrap();
    let session = SessionId::new("session").unwrap();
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
    let authored = PluginAuthoredContext::default();
    let mut record = GitAttemptRecord {
        binding: GitAttemptRequest {
            session_id: session,
            execution_id: execution,
            workflow_id: "flow".into(),
            step_id: "step".into(),
            node_id: "node".into(),
            route: GitRoute::Commit,
            capability_digest: host
                .capability_digest(&base_digest(authored).unwrap())
                .unwrap(),
        },
        chain_id: "a".repeat(64),
        ordinal: 1,
        predecessors: vec![],
        commit_predecessor: None,
    };
    let request = PluginExecutionRequest {
        operation_id: "operation".into(),
        input: serde_json::json!({"files":["file"],"message":"message"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    record.binding.workflow_id = "forged".into();
    assert_eq!(
        host.finalize(&request, authored, context, &record)
            .await
            .unwrap()
            .disposition,
        GitDisposition::NoEffect
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    record.binding.workflow_id = "flow".into();
    if !recheck {
        // Authorization passed but the claim was fenced before the mutation.
        assert!(
            host.finalize(&request, authored, context, &record)
                .await
                .is_err()
        );
        assert!(fake.token.lock().unwrap().is_none(), "no ref was updated");
        std::fs::remove_dir_all(base).unwrap();
        return;
    }
    let outcome = host
        .finalize(&request, authored, context, &record)
        .await
        .unwrap();
    assert_eq!(outcome.output, serde_json::json!({}));
    match outcome.disposition {
        GitDisposition::Committed { receipt } => {
            assert_eq!(receipt.candidate, "e".repeat(40));
            assert_eq!(receipt.branch, "refs/heads/main");
            assert_eq!(
                receipt.operation_token,
                fake.token.lock().unwrap().clone().unwrap()
            );
            assert_eq!(receipt.journal_key.len(), 64);
            assert_eq!(receipt.journal_digest.len(), 64);
        }
        other => panic!("unexpected disposition {other:?}"),
    }
    assert!(fake.calls.load(Ordering::SeqCst) >= 12);
    std::fs::remove_dir_all(base).unwrap();
}
