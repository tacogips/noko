use super::*;
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_sandbox::AdmissionPool;
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
};

struct Authority(bool);
impl GitTransportAuthority for Authority {
    fn authorize(&self, _: &GitTransportIntent) -> bool {
        self.0
    }
}
struct Fake {
    top: PathBuf,
    pushed: AtomicBool,
    calls: AtomicUsize,
    pushes: AtomicUsize,
    remote_calls: AtomicUsize,
    block: AtomicBool,
    started: tokio::sync::Notify,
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
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.block.load(Ordering::SeqCst) {
                self.started.notify_one();
                cancel.cancelled().await;
                return ProcessReport {
                    result: Err(ProcrunError::Cancelled),
                    shutdown: ShutdownProof::ConfirmedStopped,
                    owner: None,
                };
            }
            let args = &spec.args;
            let last = args.last().unwrap().as_str();
            let mut out = RunResult::default();
            if spec.stdout_limit == Some(4096) {
                let git = self.top.join(".git");
                let value = match last {
                    "--show-toplevel" => self.top.clone(),
                    "--absolute-git-dir" | "--git-common-dir" => git.clone(),
                    "objects" => git.join("objects"),
                    "index" => git.join("index"),
                    "--show-object-format" => PathBuf::from("sha1"),
                    _ => panic!("unexpected discovery"),
                };
                out.stdout = format!("{}\n", value.display()).into_bytes();
            } else if args.iter().any(|a| a == "ls-remote") {
                self.remote_calls.fetch_add(1, Ordering::SeqCst);
                let hash = if self.pushed.load(Ordering::SeqCst) {
                    "a"
                } else {
                    "b"
                };
                out.stdout = format!("{}\trefs/heads/task\n", hash.repeat(40)).into_bytes();
            } else if args.iter().any(|a| a == "push") {
                self.pushes.fetch_add(1, Ordering::SeqCst);
                self.pushed.store(true, Ordering::SeqCst);
            } else {
                assert!(args.iter().any(|a| {
                    ["cat-file", "fetch", "merge-base", "update-ref"].contains(&a.as_str())
                }));
            }
            ProcessReport {
                result: Ok(out),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}

#[tokio::test]
async fn supervised_denial_cancellation_and_replay() {
    let base = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap()
        .join("target")
        .join(format!("transport-host-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&base).unwrap();
    let top = base.join("work");
    let common = top.join(".git");
    for path in ["objects/info", "info", "refs/heads"] {
        std::fs::create_dir_all(common.join(path)).unwrap();
    }
    std::fs::write(common.join("HEAD"), "ref: refs/heads/main\n").unwrap();
    std::fs::write(common.join("index"), "index").unwrap();
    std::fs::write(
        common.join("config"),
        "[core]\nrepositoryformatversion=0\nbare=false\n",
    )
    .unwrap();
    let exe = base.join("mock-git");
    std::fs::write(&exe, "fixture").unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let git = TrustedGitExecutable::admit(&exe).unwrap();
    let destination = ApprovedDestination {
        remote: "origin".into(),
        branch: "refs/heads/task".into(),
        url: "https://example.invalid/repo".into(),
    };
    let policy = TransportPolicy {
        allowed_remotes: vec!["origin".into()],
        allowed_branches: vec!["task".into()],
        allow_local: false,
        allow_create: false,
    };
    let fake = Arc::new(Fake {
        top: top.clone(),
        pushed: AtomicBool::new(false),
        calls: AtomicUsize::new(0),
        pushes: AtomicUsize::new(0),
        remote_calls: AtomicUsize::new(0),
        block: AtomicBool::new(false),
        started: tokio::sync::Notify::new(),
    });
    let mut host = GitTransportHost {
        repository: top.clone(),
        common_dir: common,
        state_root: base.join("state"),
        reserved: vec![],
        git: git.clone(),
        helper: git,
        destination: destination.clone(),
        policy,
        timeout: Duration::from_secs(30),
        output_limit: 8192,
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
        authority: Arc::new(Authority(false)),
    };
    let grant = host
        .admit_repository(CancellationToken::new())
        .await
        .unwrap();
    let digest = grant.capability_digest("base").unwrap();
    fake.calls.store(0, Ordering::SeqCst);
    let make_intent =
        |attempt: u32, execution: &str, predecessors: Vec<String>| GitTransportIntent {
            binding: TransportBinding {
                repository: top.to_str().unwrap().into(),
                workflow_execution_id: "session".into(),
                workflow_id: "flow".into(),
                step_id: "step".into(),
                route: "push".into(),
                chain_id: "chain".into(),
                step_execution_id: execution.into(),
                attempt,
                capability_digest: digest.clone(),
                predecessors,
            },
            snapshot: TransportSnapshot {
                destination: destination.clone(),
                head: "a".repeat(40),
                expected_head: "a".repeat(40),
                tracking_ref: destination.branch.clone(),
                behind: 0,
                parents: vec!["b".repeat(40)],
                has_transport_override: false,
            },
            committed_receipt_digest: "receipt".into(),
            base_capability_digest: "base".into(),
            grant: grant.clone(),
        };
    assert!(
        host.finalize(make_intent(1, "first", vec![]), CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    host.authority = Arc::new(Authority(true));
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(
        host.finalize(make_intent(1, "first", vec![]), cancel)
            .await
            .is_err()
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    let original_bridge = host.bridge.clone();
    host.bridge = Arc::new(GitProcessBridge {
        pool: original_bridge.pool.clone(),
        runner: original_bridge.runner.clone(),
        weight: original_bridge.weight,
        operations: original_bridge.operations.clone(),
    });
    assert!(
        host.finalize(make_intent(1, "first", vec![]), CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(fake.remote_calls.load(Ordering::SeqCst), 0);
    host.bridge = original_bridge;
    // An unauthenticated private receipt must never reach the remote transport.
    let forged = noko_session::GitCommitPredecessorReceipt {
        settlement_execution_id: noko_session::ExecutionId::new("commit-execution").unwrap(),
        settlement_step_id: "commit".into(),
        receipt: noko_session::GitFinalizationReceipt {
            route: GitRoute::Commit,
            journal_key: "a".repeat(64),
            journal_digest: "b".repeat(64),
            operation_token: "forged".into(),
            candidate: "a".repeat(40),
            branch: "refs/heads/task".into(),
            remote_ref: None,
            already_committed: false,
            binding_execution_id: Some(noko_session::ExecutionId::new("commit-execution").unwrap()),
        },
    };
    assert!(
        host.finalize_from_predecessor(
            make_intent(1, "first", vec![]),
            forged,
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(fake.remote_calls.load(Ordering::SeqCst), 0);
    let objects = top.join(".git/objects");
    let saved_objects = top.join(".git/saved-objects");
    std::fs::rename(&objects, &saved_objects).unwrap();
    std::fs::create_dir(&objects).unwrap();
    assert!(grant.capability_digest("base").is_err());
    assert!(
        host.finalize(make_intent(1, "first", vec![]), CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(fake.remote_calls.load(Ordering::SeqCst), 0);
    std::fs::remove_dir(&objects).unwrap();
    std::fs::rename(saved_objects, objects).unwrap();
    let config = top.join(".git/config");
    let original_config = std::fs::read(&config).unwrap();
    std::fs::write(&config, "[core]\nrepositoryformatversion=0\nbare=false\n[remote \"origin\"]\nurl=https://example.invalid/changed\n").unwrap();
    assert!(grant.capability_digest("base").is_err());
    assert!(
        host.finalize(make_intent(1, "first", vec![]), CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(fake.remote_calls.load(Ordering::SeqCst), 0);
    std::fs::write(&config, original_config).unwrap();
    let old_destination = host.destination.clone();
    host.destination.url = "https://example.invalid/other".into();
    assert!(
        host.finalize(make_intent(1, "first", vec![]), CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(fake.remote_calls.load(Ordering::SeqCst), 0);
    host.destination = old_destination;
    let other = base.join("other-helper");
    std::fs::write(&other, "fixture").unwrap();
    std::fs::set_permissions(&other, std::fs::Permissions::from_mode(0o700)).unwrap();
    let original_helper = host.helper.clone();
    host.helper = TrustedGitExecutable::admit(&other).unwrap();
    assert!(
        host.finalize(make_intent(1, "first", vec![]), CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(fake.remote_calls.load(Ordering::SeqCst), 0);
    host.helper = original_helper;
    let result = host
        .finalize(make_intent(1, "first", vec![]), CancellationToken::new())
        .await
        .unwrap();
    assert!(result.receipt.is_some());
    let replay = host
        .finalize(
            make_intent(2, "second", vec!["first".into()]),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(replay.replayed_from.as_deref(), Some("first"));
    assert_eq!(fake.pushes.load(Ordering::SeqCst), 1);
    let intent = make_intent(3, "third", vec!["second".into(), "first".into()]);
    fake.block.store(true, Ordering::SeqCst);
    let token = CancellationToken::new();
    let child_token = token.clone();
    let task = tokio::spawn(async move { host.finalize(intent, child_token).await });
    tokio::time::timeout(Duration::from_secs(5), fake.started.notified())
        .await
        .unwrap();
    token.cancel();
    assert!(
        tokio::time::timeout(Duration::from_secs(10), task)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
    assert_eq!(fake.pushes.load(Ordering::SeqCst), 1);
    std::fs::remove_dir_all(base).unwrap();
}
