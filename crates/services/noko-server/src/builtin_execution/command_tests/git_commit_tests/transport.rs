use super::*;
use noko_adapter::{
    git_transport_host::{GitTransportAuthority, GitTransportHost, GitTransportIntent},
    git_transport_port::GitTransportDispatchAuthority,
};
use noko_gitexec::{ApprovedDestination, TransportPolicy};
use std::sync::atomic::AtomicBool;

struct Permit;
impl GitTransportAuthority for Permit {
    fn authorize(&self, _: &GitTransportIntent) -> bool {
        true
    }
}
impl GitTransportDispatchAuthority for Permit {
    fn authorize(
        &self,
        _: &PluginExecutionRequest,
        _: PluginAuthoredContext<'_>,
        _: PluginDispatchContext<'_>,
        _: &GitAttemptRecord,
    ) -> bool {
        true
    }
}
struct Git {
    top: PathBuf,
    diff: AtomicUsize,
    token: Mutex<Option<String>>,
    pushed: AtomicBool,
    pushes: AtomicUsize,
    untracked: bool,
    leases: Mutex<Vec<String>>,
    refspecs: Mutex<Vec<String>>,
    remote_observations: Mutex<Vec<bool>>,
}
impl ProcessRunner for Git {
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
            let args = &spec.args;
            let has = |v: &str| args.iter().any(|a| a == v);
            let last = args.last().map(String::as_str).unwrap_or("");
            let mut out = RunResult::default();
            if spec.args.iter().any(|arg| arg == "rev-parse")
                && spec
                    .args
                    .last()
                    .is_some_and(|arg| arg == "--show-object-format")
            {
                let git = self.top.join(".git");
                out.stdout = format!(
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
                    out.stdout = b"refs/heads/main\n".to_vec();
                } else {
                    out.exit_code = 1;
                }
            } else if has("config") {
                let value = match last {
                    "branch.main.remote" if !self.untracked => Some("origin"),
                    "branch.main.merge" if !self.untracked => Some("refs/heads/main"),
                    "branch.main.remote" | "branch.main.merge" => None,
                    "remote.origin.url" => Some("https://example.invalid/repo"),
                    "remote.origin.pushurl" => None,
                    "core.filemode" => Some("true"),
                    _ => Some("false"),
                };
                if let Some(v) = value {
                    out.stdout = format!("{v}\n").into_bytes();
                } else {
                    out.exit_code = 1;
                }
            } else if has("rev-parse") {
                if last == "@{upstream}" && self.untracked {
                    out.exit_code = 1;
                } else {
                    let value = if last == "--shared-index-path" {
                        String::new()
                    } else if last == "@{upstream}" {
                        "refs/remotes/origin/main".into()
                    } else if last.starts_with("refs/remotes/") {
                        "a".repeat(40)
                    } else if last == "HEAD^{tree}" {
                        "b".repeat(40)
                    } else if last.ends_with("^{tree}") {
                        "d".repeat(40)
                    } else if last.ends_with("^@") {
                        "a".repeat(40)
                    } else if self.token.lock().unwrap().is_some() {
                        "e".repeat(40)
                    } else {
                        "a".repeat(40)
                    };
                    out.stdout = format!("{value}\n").into_bytes();
                }
            } else if has("rev-list") {
                out.stdout = b"0\n".to_vec();
            } else if has("diff") {
                if self.diff.fetch_add(1, Ordering::SeqCst) > 0 {
                    out.stdout = b"file\0".to_vec();
                }
            } else if has("check-attr") {
                out.stdout = b"file\0filter\0unspecified\0".to_vec();
            } else if has("hash-object") {
                out.stdout = format!("{}\n", "c".repeat(40)).into_bytes();
            } else if has("update-index") {
                let path = &spec
                    .env
                    .iter()
                    .find(|(k, _)| k == "GIT_INDEX_FILE")
                    .unwrap()
                    .1;
                std::fs::write(path, b"prepared index").unwrap();
            } else if has("write-tree") {
                out.stdout = format!("{}\n", "d".repeat(40)).into_bytes();
            } else if has("commit-tree") {
                out.stdout = format!("{}\n", "e".repeat(40)).into_bytes();
            } else if has("cat-file") {
                out.stdout = if has("-p") {
                    format!(
                        "tree {}\nparent {}\n\nmessage\n",
                        "d".repeat(40),
                        "a".repeat(40)
                    )
                    .into_bytes()
                } else {
                    b"commit\n".to_vec()
                };
            } else if has("ls-remote") {
                let exists = !self.untracked || self.pushed.load(Ordering::SeqCst);
                self.remote_observations.lock().unwrap().push(exists);
                if exists {
                    let hash = if self.pushed.load(Ordering::SeqCst) {
                        "e"
                    } else {
                        "a"
                    };
                    out.stdout = format!("{}\trefs/heads/main\n", hash.repeat(40)).into_bytes();
                }
            } else if has("push") {
                self.leases.lock().unwrap().extend(
                    args.iter()
                        .filter(|a| a.starts_with("--force-with-lease="))
                        .cloned(),
                );
                self.refspecs.lock().unwrap().push(last.to_owned());
                self.pushes.fetch_add(1, Ordering::SeqCst);
                self.pushed.store(true, Ordering::SeqCst);
            } else if has("update-ref") {
                if let Some(token) = args
                    .iter()
                    .find_map(|a| a.strip_prefix("noko-finalization:"))
                {
                    *self.token.lock().unwrap() = Some(token.into());
                }
            } else if has("log") {
                if let Some(token) = self.token.lock().unwrap().as_ref() {
                    out.stdout =
                        format!("{}\0noko-finalization:{token}\0", "e".repeat(40)).into_bytes();
                }
            } else if !(has("ls-files") || has("diff-index") || has("fetch") || has("merge-base")) {
                panic!("unexpected command {args:?}");
            }
            ProcessReport {
                result: Ok(out),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}

struct TransportProbe(Arc<dyn PluginExecutor>, bool);
impl PluginExecutor for TransportProbe {
    fn execute<'a>(
        &'a self,
        t: &'a AuthorizedPluginTarget,
        r: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0.execute(t, r)
    }
    fn git_capability_digest(
        &self,
        w: &WorkflowId,
        t: &AuthorizedPluginTarget,
        b: &str,
    ) -> Result<Option<String>, AdapterError> {
        self.0.git_capability_digest(w, t, b)
    }
    fn execute_git_finalization<'a>(
        &'a self,
        t: &'a AuthorizedPluginTarget,
        r: &'a PluginExecutionRequest,
        a: PluginAuthoredContext<'a>,
        c: PluginDispatchContext<'a>,
        rec: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            let result = self.0.execute_git_finalization(t, r, a, c, rec).await?;
            if rec.binding.route != noko_session::GitRoute::Commit {
                assert!(rec.commit_predecessor.is_some());
                if self.1 {
                    assert!(matches!(result.disposition, GitDisposition::NoEffect));
                    return Ok(result);
                }
                let replay = self.0.execute_git_finalization(t, r, a, c, rec).await?;
                assert!(matches!(
                    result.disposition,
                    GitDisposition::Committed { .. }
                ));
                assert_eq!(replay, result);
                let mut forged = rec.clone();
                forged
                    .commit_predecessor
                    .as_mut()
                    .unwrap()
                    .receipt
                    .candidate = "f".repeat(40);
                let denied = self.0.execute_git_finalization(t, r, a, c, &forged).await?;
                assert!(matches!(denied.disposition, GitDisposition::Ambiguous));
            }
            Ok(result)
        })
    }
}

#[tokio::test]
async fn catalog_runner_transport_branch_creation_and_replay() {
    for (route, untracked) in [
        ("noko/git-push", false),
        ("noko/git-publish-branch", false),
        ("noko/git-publish-branch", true),
        ("noko/git-push", true),
    ] {
        let denied = untracked && route == "noko/git-push";
        let (temp, mut host, _, _) = git_fixture();
        let root = temp.path().canonicalize().unwrap();
        let registry = root.join("temporary-workflows");
        for path in [
            ".registry-state/locks",
            ".registry-state/transactions",
            "flow",
        ] {
            std::fs::create_dir_all(registry.join(path)).unwrap();
        }
        std::fs::set_permissions(
            registry.join(".registry-state"),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        let definition = json!({"id":"flow", "nodes":[{"id":"commit-node","kind":"plugin","pluginId":"noko/git-commit"},{"id":"transport-node","kind":"plugin","pluginId":route}], "steps":[{"id":"commit","nodeId":"commit-node"},{"id":"transport","nodeId":"transport-node"}], "transitions":[{"fromStepId":"commit","target":{"kind":"local","toStepId":"transport"}}]});
        std::fs::write(
            registry.join("flow/workflow.json"),
            serde_json::to_vec(&definition).unwrap(),
        )
        .unwrap();
        std::fs::create_dir_all(root.join("project")).unwrap();
        let catalog = Arc::new(Catalog::new(
            root.join("project"),
            root.clone(),
            MutableRegistry::new(registry, root.clone()),
        ));
        let (_, bundle) = catalog
            .load_resolved(&WorkflowQuery {
                scope: WorkflowScope::User,
                name: "flow".into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap();
        let source = bundle.source_pin.unwrap();
        let origin = source.origin_id.clone();
        let work = root.join("work");
        let common = work.join(".git");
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
        std::fs::write(work.join("file"), "content").unwrap();
        let executable = root.join("fake-git");
        std::fs::write(&executable, "fixture").unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        let fake = Arc::new(Git {
            top: work.clone(),
            diff: AtomicUsize::new(0),
            token: Mutex::new(None),
            pushed: AtomicBool::new(false),
            pushes: AtomicUsize::new(0),
            untracked,
            leases: Mutex::new(Vec::new()),
            refspecs: Mutex::new(Vec::new()),
            remote_observations: Mutex::new(Vec::new()),
        });
        let bridge = Arc::new(GitProcessBridge {
            pool: Arc::new(
                noko_sandbox::AdmissionPool::new(
                    &root.join("git-pool"),
                    1,
                    Duration::from_secs(2),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            runner: fake.clone(),
            weight: 1,
            operations: Arc::new(tokio::sync::Semaphore::new(1)),
        });
        let git = TrustedGitExecutable::admit(&executable).unwrap();
        let candidate = CommitGrantCandidate::new(
            "owner".into(),
            origin.clone(),
            "flow".into(),
            work.clone(),
            common.clone(),
            None,
            4,
            100,
            Duration::from_secs(120),
            |_, _| false,
        )
        .unwrap();
        let commit = Arc::new(GitCommitHost {
            identity: candidate.identity("Example", 1_700_000_000).unwrap(),
            candidate,
            owner: "owner".into(),
            origin: origin.clone(),
            workflow: "flow".into(),
            repository: work.clone(),
            common_dir: common.clone(),
            state_root: root.join("git-state"),
            reserved: vec![],
            git: git.clone(),
            bridge: bridge.clone(),
            authority: Arc::new(NoAuthority),
        });
        let transport = Arc::new(GitTransportHost {
            repository: work,
            common_dir: common,
            state_root: root.join("git-state"),
            reserved: vec![],
            git: git.clone(),
            helper: git,
            destination: ApprovedDestination {
                remote: "origin".into(),
                branch: "refs/heads/main".into(),
                url: "https://example.invalid/repo".into(),
            },
            policy: TransportPolicy {
                allowed_remotes: vec!["origin".into()],
                allowed_branches: vec!["main".into()],
                allow_local: false,
                allow_create: untracked,
            },
            timeout: Duration::from_secs(120),
            output_limit: 8192,
            bridge,
            authority: Arc::new(Permit),
        });
        let repository = transport
            .admit_repository(CancellationToken::new())
            .await
            .unwrap();
        let flow = WorkflowId::new("flow").unwrap();
        host.ports.grants.clear();
        host.ports.grants.insert(
            (origin.clone(), flow.clone()),
            WorkflowGrants {
                git_commit: Some(GitCommitGrant {
                    resources: commit,
                    source: source.clone(),
                }),
                git_transport: Some(GitTransportGrant {
                    owner: "owner".into(),
                    workflow: "flow".into(),
                    source: source.clone(),
                    host: transport,
                    repository,
                }),
                caller_ceiling: ScopeSet::new(["noko/git-commit", route]).unwrap(),
                ..Default::default()
            },
        );
        let store = host.ports.store.clone();
        let clock = host.ports.clock.clone();
        let inline = Arc::new(InlineCatalogFactory {
            catalog: catalog.clone(),
            selectors: [("flow".into(), (origin.clone(), flow.clone()))].into(),
            plugins: PluginCatalog {
                allowed: [
                    PluginId::new("noko/git-commit").unwrap(),
                    PluginId::new(route).unwrap(),
                ]
                .into(),
            },
            actions: vec![],
            max_loop_iterations: 0,
            ports: InlineDispatchPorts {
                clock: clock.clone(),
                monitored: Arc::new(Ports),
                monitored_factory: None,
                output: Arc::new(Ports),
                projector: Arc::new(Ports),
                plugin_resolver: None,
                plugin_executor: None,
                distributed: None,
                inputs: [
                    (
                        (
                            origin.clone(),
                            flow.clone(),
                            NodeId::new("commit-node").unwrap(),
                        ),
                        json!({"files":["file"],"message":"message"}),
                    ),
                    (
                        (
                            origin.clone(),
                            flow.clone(),
                            NodeId::new("transport-node").unwrap(),
                        ),
                        json!({}),
                    ),
                ]
                .into(),
            },
        });
        let factory = catalog_execution_factory(inline, Arc::new(Ports), host.ports).unwrap();
        let trusted = factory.resolve("flow", None).unwrap();
        let validation = ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        let request = || PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(2),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let runner = WorkflowRunner::default();
        let workflow = runner.prepare(request(), &validation).unwrap().workflow;
        let mut driver = factory
            .driver_for_owner(
                &workflow,
                &trusted.payloads,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner"),
            )
            .unwrap()
            .with_local_routes(&trusted.payloads)
            .unwrap();
        let cancel = CancellationToken::new();
        driver.plugin_executor = Some(Arc::new(TransportProbe(
            driver.plugin_executor.take().unwrap(),
            denied,
        )));
        let owned = Owned {
            store: store.clone(),
            admission: json!({"version":3,"workflowSource":{"originId":source.origin_id,"mutableRegistryDigest":source.mutable_registry_digest,"definitionRevision":source.definition_revision}}),
        };
        let runtime = SequentialRun {
            store: &owned,
            clock,
            driver: &driver,
            observers: &[],
            cancel,
            default_step_timeout_ms: None,
        };
        let session = SessionId::new("transport-run").unwrap();
        let result = runner
            .run_sequential(request(), &validation, session.clone(), &runtime)
            .await;
        if denied {
            assert!(matches!(
                result,
                Err(noko_runner::runner::execution::SequentialRunError::Step(ref failure))
                    if failure.kind == noko_session::FailureKind::PolicyBlocked
            ));
            let result = owned.load(&session).unwrap();
            assert_eq!(result.status, noko_session::SessionStatus::Failed);
            assert_eq!(result.executions.len(), 2);
            assert_eq!(result.executions[1].step_id.as_str(), "transport");
            assert_eq!(
                result.executions[1].status,
                noko_session::ExecutionStatus::Failed
            );
            assert_eq!(
                result.executions[1].failure_kind,
                Some(noko_session::FailureKind::PolicyBlocked)
            );
            assert_eq!(owned.git_finalization_receipts(&session).unwrap().len(), 1);
            assert_eq!(fake.pushes.load(Ordering::SeqCst), 0);
            assert!(fake.leases.lock().unwrap().is_empty());
            assert!(fake.refspecs.lock().unwrap().is_empty());
            assert!(!fake.pushed.load(Ordering::SeqCst));
        } else {
            let result = result.unwrap();
            assert_eq!(result.status, noko_session::SessionStatus::Completed);
            let receipts = owned.git_finalization_receipts(&session).unwrap();
            assert_eq!(receipts.len(), 2);
            assert_eq!(receipts[1].remote_ref.as_deref(), Some("refs/heads/main"));
            assert_eq!(fake.pushes.load(Ordering::SeqCst), 1);
            if untracked {
                assert_eq!(
                    *fake.leases.lock().unwrap(),
                    ["--force-with-lease=refs/heads/main:"]
                );
                assert_eq!(
                    *fake.refspecs.lock().unwrap(),
                    ["refs/heads/noko-source:refs/heads/main"]
                );
                let observations = fake.remote_observations.lock().unwrap();
                assert_eq!(observations.first(), Some(&false));
                assert!(observations.len() >= 2 && observations[1..].iter().all(|exists| *exists));
                assert!(fake.pushed.load(Ordering::SeqCst));
            }
        }
    }
}
