use super::media_dispatch_tests::Ports;
use super::*;
use noko_adapter::{
    git_commit_host::{GitCommitAuthority, GitCommitHost},
    git_process_bridge::GitProcessBridge,
};
use noko_gitexec::{CommitGrantCandidate, TrustedGitExecutable};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{WorkflowRunner, execution::SequentialRun},
};
use noko_session::{
    AdapterFuture, GitAttemptRecord, GitAttemptRequest, GitDisposition, GitFinalizationReceipt,
    GitFinalizationStore, GitFinalizeOutcome, GitLineageError, NodeOutcome, PluginDispatchContext,
    SessionId, SessionSnapshot, SessionStore, StoreError,
};
use noko_workflow::{
    model::NodeId,
    validate::{PluginCatalog, ValidationContext},
};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{
        Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};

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
            if spec.args.iter().any(|arg| arg == "rev-parse")
                && spec
                    .args
                    .last()
                    .is_some_and(|arg| arg == "--show-object-format")
            {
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

struct NoAuthority;
impl GitCommitAuthority for NoAuthority {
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
struct Owned {
    store: Arc<SqliteStore>,
    admission: Value,
}
impl SessionStore for Owned {
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn git_finalization_store(&self) -> Option<&dyn GitFinalizationStore> {
        Some(self)
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }
    fn save(&self, s: &SessionSnapshot) -> Result<(), StoreError> {
        match self.store.load(&s.session_id) {
            Err(StoreError::NotFound) => {
                self.store
                    .create_owned_snapshot_with_admission(s, "owner", "flow", &self.admission)
            }
            _ => self.store.save(s),
        }
    }
}
impl GitFinalizationStore for Owned {
    fn stage_git_attempt(
        &self,
        r: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        self.store.stage_git_attempt(r, "owner")
    }
    fn git_attempt_for_reentry(
        &self,
        r: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        self.store.git_attempt_for_reentry(r, "owner")
    }
    fn settle_git_attempt(
        &self,
        r: &GitAttemptRecord,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        d: &GitDisposition,
    ) -> Result<(), GitLineageError> {
        self.store.settle_git_attempt(r, "owner", a, b, d)
    }
    fn git_commit_predecessor_receipt(
        &self,
        request: &noko_session::GitCommitPredecessorRequest,
    ) -> Result<Option<noko_session::GitCommitPredecessorReceipt>, GitLineageError> {
        self.store.git_commit_predecessor_receipt(request, "owner")
    }
    fn git_finalization_receipts(
        &self,
        s: &SessionId,
    ) -> Result<Vec<GitFinalizationReceipt>, GitLineageError> {
        self.store.git_finalization_receipts(s, "owner")
    }
}
struct Probe {
    inner: Arc<dyn PluginExecutor>,
    fake: Arc<Fake>,
}
impl PluginExecutor for Probe {
    fn execute<'a>(
        &'a self,
        t: &'a AuthorizedPluginTarget,
        r: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.inner.execute(t, r)
    }
    fn git_capability_digest(
        &self,
        w: &WorkflowId,
        t: &AuthorizedPluginTarget,
        b: &str,
    ) -> Result<Option<String>, AdapterError> {
        self.inner.git_capability_digest(w, t, b)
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
            let mut forged = rec.clone();
            forged.chain_id = "f".repeat(64);
            assert!(matches!(
                self.inner
                    .execute_git_finalization(t, r, a, c, &forged)
                    .await,
                Err(_)
                    | Ok(GitFinalizeOutcome {
                        disposition: GitDisposition::NoEffect,
                        ..
                    })
            ));
            let mut forged = rec.clone();
            forged.binding.node_id = "other".into();
            assert!(matches!(
                self.inner
                    .execute_git_finalization(t, r, a, c, &forged)
                    .await,
                Err(_)
                    | Ok(GitFinalizeOutcome {
                        disposition: GitDisposition::NoEffect,
                        ..
                    })
            ));
            let bad = PluginExecutionRequest {
                operation_id: "forged".into(),
                ..r.clone()
            };
            assert!(matches!(
                self.inner
                    .execute_git_finalization(t, &bad, a, c, rec)
                    .await,
                Err(_)
                    | Ok(GitFinalizeOutcome {
                        disposition: GitDisposition::NoEffect,
                        ..
                    })
            ));
            assert_eq!(self.fake.calls.load(Ordering::SeqCst), 0);
            let result = self
                .inner
                .execute_git_finalization(t, r, a, c, rec)
                .await
                .expect("valid commit attempt");
            let replay = self
                .inner
                .execute_git_finalization(t, r, a, c, rec)
                .await
                .expect("exact replay");
            match replay.disposition {
                GitDisposition::Committed { receipt } => assert!(receipt.already_committed),
                other => panic!("unexpected replay {other:?}"),
            }
            Ok(result)
        })
    }
}

fn git_fixture() -> (
    tempfile::TempDir,
    ServerBuiltinHost<NoNetwork, NoBrowser>,
    Arc<Synthetic>,
    PathBuf,
) {
    use std::os::unix::fs::PermissionsExt;
    let target = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap()
        .join("target");
    let temp = tempfile::tempdir_in(target).unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let exe = root.join("synthetic-executable");
    std::fs::write(&exe, b"fixture").unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    ));
    let runner = Arc::new(Synthetic {
        started: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
    });
    let launch_root = root.clone();
    let grant = CommandGrant {
        executables: [exe.clone()].into(),
        working_roots: vec![root.clone()],
        base_directory: root.clone(),
        env_allowlist: ["SAFE".into()].into(),
        allow_templated_arguments: false,
        timeout_ceiling: Duration::from_secs(2),
        weight: 1,
    };
    let ports = BuiltinPorts {
        root: root.clone(),
        grants: [(
            ("origin".into(), WorkflowId::new("flow").unwrap()),
            WorkflowGrants {
                command: Some(grant),
                ..Default::default()
            },
        )]
        .into(),
        command: Some(CommandPorts {
            media_runner: None,
            runner: runner.clone(),
            pool: Arc::new(
                noko_sandbox::AdmissionPool::new(
                    &root.join("admission"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
        }),
        data_config: Arc::new(Dummy),
        store,
        clock: Arc::new(noko_clock::SystemClock),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
        stores: vec![],
        admission: Arc::new(|| {
            Ok(
                PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                    .unwrap(),
            )
        }),
        launch: Arc::new(move || PluginLaunchHost {
            app_root: launch_root.clone(),
            owner_home: launch_root.clone(),
            worker_executable: launch_root.join("unused"),
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Dummy),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(2),
    };
    (temp, ServerBuiltinHost::new(ports).unwrap(), runner, exe)
}
#[tokio::test]
async fn catalog_runner_commit_replay_and_grant_refusals() {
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
    std::fs::write(registry.join("flow/workflow.json"), br#"{"id":"flow","nodes":[{"id":"n","kind":"plugin","pluginId":"noko/git-commit"}],"steps":[{"id":"step","nodeId":"n"}]}"#).unwrap();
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
    let fake = Arc::new(Fake {
        top: work.clone(),
        calls: AtomicUsize::new(0),
        diff: AtomicUsize::new(0),
        token: Mutex::new(None),
    });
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
    let resources = Arc::new(GitCommitHost {
        identity: candidate.identity("Example", 1_700_000_000).unwrap(),
        candidate,
        owner: "owner".into(),
        origin: origin.clone(),
        workflow: "flow".into(),
        repository: work,
        common_dir: common,
        state_root: root.join("git-state"),
        reserved: vec![],
        git: TrustedGitExecutable::admit(&executable).unwrap(),
        bridge: Arc::new(GitProcessBridge {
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
        }),
        authority: Arc::new(NoAuthority),
    });
    let grant = GitCommitGrant {
        resources,
        source: source.clone(),
    };
    let flow = WorkflowId::new("flow").unwrap();
    host.ports.grants.clear();
    host.ports.grants.insert(
        (origin.clone(), flow.clone()),
        WorkflowGrants {
            git_commit: Some(grant.clone()),
            caller_ceiling: ScopeSet::new(["noko/git-commit"]).unwrap(),
            ..Default::default()
        },
    );
    let store = host.ports.store.clone();
    let clock = host.ports.clock.clone();
    let inline = Arc::new(InlineCatalogFactory {
        catalog: catalog.clone(),
        selectors: [("flow".into(), (origin.clone(), flow.clone()))].into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/git-commit").unwrap()].into(),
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
            inputs: [(
                (origin.clone(), flow.clone(), NodeId::new("n").unwrap()),
                json!({"files":["file"],"message":"message"}),
            )]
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
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runner = WorkflowRunner::default();
    let workflow = runner.prepare(request(), &validation).unwrap().workflow;
    assert!(
        super::super::git_commit::bind(
            Some(&grant),
            Some("wrong"),
            &origin,
            Some(&origin),
            &workflow,
            Some(&catalog),
            &store
        )
        .is_none()
    );
    assert!(
        super::super::git_commit::bind(
            Some(&grant),
            Some("owner"),
            &origin,
            Some(&"wrong".into()),
            &workflow,
            Some(&catalog),
            &store
        )
        .is_none()
    );
    let mut wrong = grant.clone();
    wrong.source.origin_id = "wrong".into();
    assert!(
        super::super::git_commit::bind(
            Some(&wrong),
            Some("owner"),
            &origin,
            Some(&origin),
            &workflow,
            Some(&catalog),
            &store
        )
        .is_none()
    );
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    let mut driver = factory
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner"),
        )
        .unwrap();
    let inner = driver.plugin_executor.take().unwrap();
    driver.plugin_executor = Some(Arc::new(Probe {
        inner,
        fake: fake.clone(),
    }));
    let owned = Owned {
        store: store.clone(),
        admission: json!({"version":3,"workflowSource":{"originId":source.origin_id,"mutableRegistryDigest":source.mutable_registry_digest,"definitionRevision":source.definition_revision}}),
    };
    let runtime = SequentialRun {
        store: &owned,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let session = SessionId::new("commit-run").unwrap();
    let result = runner
        .run_sequential(request(), &validation, session.clone(), &runtime)
        .await
        .unwrap();
    assert_eq!(result.status, noko_session::SessionStatus::Completed);
    assert_eq!(result.executions[0].accepted_output, Some(json!({})));
    let receipts = owned.git_finalization_receipts(&session).unwrap();
    assert_eq!(receipts.len(), 1);
    assert_eq!(receipts[0].candidate, "e".repeat(40));
    assert!(
        !result.executions[0]
            .accepted_output
            .as_ref()
            .unwrap()
            .to_string()
            .contains(&receipts[0].operation_token)
    );
    assert!(fake.calls.load(Ordering::SeqCst) >= 12);
}

#[path = "git_commit_tests/transport.rs"]
mod transport;
