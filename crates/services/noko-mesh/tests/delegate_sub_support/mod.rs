use super::*;

#[tokio::test]
async fn signal_escalation_is_redacted_and_persisted() {
    use noko_mesh::{
        delegate_sub::{SubSignalContext, handle_sub_signal},
        outbox::Outbox,
    };
    use noko_orchestrator::{launcher::DroneSignal, state::EscalationKind};
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    let mut redactor = noko_redact::Redactor::new();
    redactor.register_secret("secret-token");
    let context = SubSignalContext {
        task: "a",
        attempt: 1,
        target: "main",
        epoch: 1,
        now_ms: 0,
        outbox_capacity: 1,
        wait_user_timeout_ms: 100,
        redactor: &redactor,
        progress: None,
    };
    handle_sub_signal(
        &mut s,
        &context,
        DroneSignal::Escalation {
            request_id: "r".parse().unwrap(),
            kind: EscalationKind::Question {
                prompt: "secret-token".into(),
                options: vec![],
            },
        },
    )
    .await
    .unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    let queue = Outbox::with_defaults(db::open(&path, &noko_clock::SystemClock).unwrap()).unwrap();
    let entries = queue.due("main", 0, 10).unwrap();
    assert_eq!(entries.len(), 1);
    assert!(!entries[0].payload_json.contains("secret-token"));
    assert!(entries[0].payload_json.contains("[REDACTED]"));
}

#[tokio::test]
async fn escalation_timeout_claims_only_unanswered_running_attempt() {
    use noko_mesh::delegate_sub::{SubSignalContext, handle_sub_signal};
    use noko_orchestrator::{launcher::DroneSignal, state::EscalationKind};
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    s.start("a", 1).unwrap();
    let redactor = noko_redact::Redactor::new();
    let context = SubSignalContext {
        task: "a",
        attempt: 1,
        target: "main",
        epoch: 1,
        now_ms: 50,
        outbox_capacity: 5,
        wait_user_timeout_ms: 100,
        redactor: &redactor,
        progress: None,
    };
    handle_sub_signal(
        &mut s,
        &context,
        DroneSignal::Escalation {
            request_id: "r".parse().unwrap(),
            kind: EscalationKind::HardTimeout,
        },
    )
    .await
    .unwrap();
    assert!(!s.claim_expired_wait("a", 1, 149).unwrap());
    assert!(s.claim_expired_wait("a", 1, 150).unwrap());
    assert!(!s.claim_expired_wait("a", 1, 150).unwrap());
    assert_eq!(
        s.cancel("a", 1, false, 150).unwrap(),
        CancelResult::CancelPending
    );
    let mut s2 = store(&dir);
    s2.admit("b", 1, 2).unwrap();
    s2.start("b", 1).unwrap();
    let context2 = SubSignalContext {
        task: "b",
        ..context
    };
    handle_sub_signal(
        &mut s2,
        &context2,
        DroneSignal::Escalation {
            request_id: "r".parse().unwrap(),
            kind: EscalationKind::HardTimeout,
        },
    )
    .await
    .unwrap();
    assert_eq!(
        s2.answer("b", 1, "r", &json!("ok")).unwrap(),
        AnswerResult::Resolved
    );
    assert!(!s2.claim_expired_wait("b", 1, 150).unwrap());
}

#[test]
fn local_output_commit_precedes_durable_result() {
    use noko_mesh::{
        delegate_sub::{SubResultContext, commit_launch_result},
        outbox::{EnqueueOutcome, Outbox},
        rpc::ResultParams,
    };
    use noko_orchestrator::{
        caps::{
            Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
            WorkspaceSnapshot,
        },
        launcher::{LaunchOutcome, OutputPayload},
        output_ref::OutputStore,
        receipt::DroneTerminalStatus,
    };
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    let root = dir.path().canonicalize().unwrap().join("private");
    let mut outputs = OutputStore::open(
        &root,
        noko_orchestrator::db::open(&root.join("orchestrator.sqlite"), &noko_clock::SystemClock)
            .unwrap(),
    )
    .unwrap();
    let drone = uuid::Uuid::now_v7().try_into().unwrap();
    let task = format!("main/{drone}");
    let plan = ResolvedLaunchPlan {
        payloads: Default::default(),
        drone_id: drone,
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        definition: json!({}),
        definition_sha256: "0".repeat(64),
        params: json!({}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    s.admit(&task, 1, 1).unwrap();
    let path = root.join("result.txt");
    std::fs::write(&path, b"hello").unwrap();
    let outcome = LaunchOutcome {
        terminal: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifacts: vec![],
        output: OutputPayload {
            media_type: "text/plain".into(),
            path,
        },
    };
    let ctx = SubResultContext {
        task: &task,
        target: "main",
        epoch: 1,
        now_ms: 0,
        outbox_capacity: 0,
    };
    assert_eq!(
        commit_launch_result(&mut s, &mut outputs, &plan, &outcome, None, &ctx).unwrap(),
        EnqueueOutcome::Enqueued
    );
    assert_eq!(
        s.admit("other", 1, 1).unwrap(),
        DelegateAck::Rejected(noko_mesh::rpc::RejectReason::Overloaded)
    );
    let mut queue = Outbox::with_defaults(
        db::open(&root.join("mesh.sqlite"), &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    assert!(queue.due("main", 0, 1).unwrap().is_empty());
    assert_eq!(queue.promote_results("main").unwrap(), 1);
    // The rejected attempt remains fenced even after capacity is restored.
    assert_eq!(
        s.admit("other", 1, 1).unwrap(),
        DelegateAck::Rejected(noko_mesh::rpc::RejectReason::Overloaded)
    );
    assert_eq!(s.admit("other", 2, 1).unwrap(), DelegateAck::Accepted);
    let result: ResultParams =
        serde_json::from_str(&queue.due("main", 0, 1).unwrap()[0].payload_json).unwrap();
    assert_eq!(result.output.byte_len, 5);
    assert_eq!(result.receipt.status, "Completed");
}

struct EmptyQuota;
impl noko_mesh::telemetry::QuotaProbe for EmptyQuota {
    fn quotas(&self) -> noko_mesh::telemetry::BoxFuture<'_, Vec<noko_mesh::rpc::AiQuotaHeadroom>> {
        Box::pin(async { vec![] })
    }
}

pub(super) struct EndpointFixture {
    pub main: noko_mesh::transport::MeshConnection,
    pub sub: noko_mesh::transport::MeshConnection,
    pub outputs: std::sync::Arc<tokio::sync::Mutex<noko_orchestrator::output_ref::OutputStore>>,
    pub epoch: u64,
    pub store: std::sync::Arc<tokio::sync::Mutex<SubTaskStore>>,
    pub launcher: std::sync::Arc<noko_orchestrator::launcher::testing::ScriptedLauncher>,
    pub outbox: std::sync::Arc<tokio::sync::Mutex<noko_mesh::outbox::Outbox>>,
    pub(super) _dirs: (tempfile::TempDir, tempfile::TempDir),
    pub(super) _guards: (
        noko_mesh::handshake::NodeEpochGuard,
        noko_mesh::handshake::NodeEpochGuard,
    ),
    task: tokio::task::JoinHandle<()>,
}
impl Drop for EndpointFixture {
    fn drop(&mut self) {
        self.task.abort();
    }
}
impl EndpointFixture {
    pub async fn new() -> Self {
        Self::with_launcher(None).await
    }
    pub async fn with_launcher(
        custom: Option<std::sync::Arc<dyn noko_orchestrator::launcher::DroneLauncher>>,
    ) -> Self {
        Self::with_workspace(
            custom,
            std::sync::Arc::new(noko_mesh::delegate_sub::NoWorkspace),
        )
        .await
    }
    pub async fn with_workspace(
        custom: Option<std::sync::Arc<dyn noko_orchestrator::launcher::DroneLauncher>>,
        workspace: std::sync::Arc<dyn noko_mesh::delegate_sub::WorkspaceImporter>,
    ) -> Self {
        Self::with_workspace_and_capacity(custom, workspace, 1).await
    }
    pub async fn with_workspace_and_capacity(
        custom: Option<std::sync::Arc<dyn noko_orchestrator::launcher::DroneLauncher>>,
        workspace: std::sync::Arc<dyn noko_mesh::delegate_sub::WorkspaceImporter>,
        capacity: u64,
    ) -> Self {
        use noko_mesh::{
            bundle::BundleCache,
            delegate_sub::SubExecutor,
            framing::MeshLimits,
            handshake::{HandshakeStore, start_node_epoch},
            identity::{ListenPolicy, StaticPeerResolver},
            outbox::Outbox,
            rpc::{HelloParams, NodeRole, WireMethod},
            telemetry::CapabilityConfig,
            transport::MeshConnection,
        };
        use noko_orchestrator::{launcher::testing::ScriptedLauncher, output_ref::OutputStore};
        use std::{collections::BTreeMap, sync::Arc};
        use tokio::sync::Mutex;
        let root = std::env::temp_dir().canonicalize().unwrap();
        let main_dir = tempfile::tempdir_in(&root).unwrap();
        let sub_dir = tempfile::tempdir_in(&root).unwrap();
        let main_guard = start_node_epoch(main_dir.path()).unwrap();
        let sub_guard = start_node_epoch(sub_dir.path()).unwrap();
        let main_store = HandshakeStore::open(main_dir.path(), NodeRole::Main, "main").unwrap();
        let sub_store = HandshakeStore::open(sub_dir.path(), NodeRole::Sub, "sub").unwrap();
        let main_peer = "main-peer".parse().unwrap();
        let sub_peer = "sub-peer".parse().unwrap();
        main_store
            .enroll_peer("sub", &sub_peer, NodeRole::Sub)
            .unwrap();
        sub_store
            .enroll_peer("main", &main_peer, NodeRole::Main)
            .unwrap();
        let app_root = sub_dir.path().join("private");
        let dbpath = app_root.join("mesh.sqlite");
        let store =
            SubTaskStore::new(db::open(&dbpath, &noko_clock::SystemClock).unwrap()).unwrap();
        let outbox =
            Outbox::with_defaults(db::open(&dbpath, &noko_clock::SystemClock).unwrap()).unwrap();
        let outputs = OutputStore::open(
            &app_root,
            noko_orchestrator::db::open(
                &app_root.join("orchestrator.sqlite"),
                &noko_clock::SystemClock,
            )
            .unwrap(),
        )
        .unwrap();
        let store = Arc::new(Mutex::new(store));
        let launcher = Arc::new(ScriptedLauncher::default());
        let outbox = Arc::new(Mutex::new(outbox));
        let outputs = Arc::new(Mutex::new(outputs));
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_secret("secret-token");
        let executor = SubExecutor::new(
            store.clone(),
            custom.unwrap_or_else(|| launcher.clone()),
            outputs.clone(),
            outbox.clone(),
            Arc::new(EmptyQuota),
            CapabilityConfig::default(),
            Default::default(),
            capacity,
            workspace,
            Arc::new(BundleCache::open(&app_root).unwrap()),
            app_root,
            Arc::new(redactor),
            None,
        );
        let executor = Arc::new(executor);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let a = StaticPeerResolver(BTreeMap::from([(addr.ip(), sub_peer)]));
        let b = StaticPeerResolver(BTreeMap::from([(addr.ip(), main_peer)]));
        let (main, sub) = tokio::join!(
            MeshConnection::dial(addr, &a, main_store, MeshLimits::default()),
            MeshConnection::accept(
                &listener,
                ListenPolicy::Loopback,
                &b,
                sub_store,
                MeshLimits::default()
            )
        );
        let main = main.unwrap();
        let sub = sub.unwrap();
        let sub_server = sub.clone();
        let serving_executor = executor.clone();
        let task = tokio::spawn(async move {
            let _ = sub_server.serve_inbound(serving_executor).await;
        });
        main.request(
            WireMethod::AgentHello,
            serde_json::to_value(HelloParams {
                protocol_versions: vec![2],
                env_id: "main".into(),
                bot_id: main_guard.bot_id.clone(),
                epoch: main_guard.epoch,
                role: NodeRole::Main,
            })
            .unwrap(),
        )
        .await
        .unwrap();
        Self {
            main,
            sub,
            outputs,
            epoch: main_guard.epoch,
            store,
            launcher,
            outbox,
            _dirs: (main_dir, sub_dir),
            _guards: (main_guard, sub_guard),
            task,
        }
    }
    pub fn params(&self) -> noko_mesh::rpc::DelegateParams {
        noko_mesh::rpc::DelegateParams {
            task_id: format!("main/{}", uuid::Uuid::now_v7()),
            attempt_id: 1,
            hop_count: 0,
            topic_id: "topic:test".into(),
            workflow_sha256: "0".repeat(64),
            params: json!({}),
            required_tags: vec![],
            required_capabilities: vec![],
            required_vendors: vec![],
            policy: noko_mesh::rpc::TopicSandboxCeiling {
                allowed_executables: None,
                denied_executables: vec![],
                max_tier: None,
            },
            workspace: noko_mesh::rpc::WorkspaceSpec {
                mode: noko_mesh::rpc::WorkspaceMode::None,
                base_commit: None,
                has_patch: false,
            },
            wait_user_timeout_s: 1,
            deadline_ms: 10000,
            epoch: self.epoch,
        }
    }
    pub async fn delegate(
        &self,
        params: noko_mesh::rpc::DelegateParams,
    ) -> std::io::Result<serde_json::Value> {
        self.main
            .request(
                noko_mesh::rpc::WireMethod::DroneDelegate,
                serde_json::to_value(params).unwrap(),
            )
            .await
    }
}

async fn request<T: serde::Serialize, R: serde::de::DeserializeOwned>(
    peer: &EndpointFixture,
    method: noko_mesh::rpc::WireMethod,
    params: T,
) -> R {
    serde_json::from_value(
        peer.main
            .request(method, serde_json::to_value(params).unwrap())
            .await
            .unwrap(),
    )
    .unwrap()
}

pub(super) async fn replay_terminal_returns_terminal() {
    let peer = EndpointFixture::new().await;
    let req = peer.params();
    peer.store.lock().await.admit(&req.task_id, 1, 1).unwrap();
    peer.store
        .lock()
        .await
        .finish(&req.task_id, 1, "Completed")
        .unwrap();
    let ack: DelegateAck = serde_json::from_value(peer.delegate(req).await.unwrap()).unwrap();
    assert_eq!(
        ack,
        DelegateAck::ReplayTerminal {
            status: "Completed".into()
        }
    );
}

pub(super) async fn answer_resolves_once_conflict_on_different() {
    use noko_mesh::rpc::{AnswerParams, WireMethod};
    use noko_orchestrator::state::EscalationAnswer;
    let peer = EndpointFixture::new().await;
    let task = peer.params().task_id;
    peer.store.lock().await.admit(&task, 1, 1).unwrap();
    peer.store
        .lock()
        .await
        .record_request(&task, 1, "request")
        .unwrap();
    let mut answer = AnswerParams {
        task_id: task,
        attempt_id: 1,
        request_id: "request".into(),
        answer: serde_json::to_value(EscalationAnswer::Text("yes".into())).unwrap(),
        epoch: peer.epoch,
    };
    assert_eq!(
        request::<_, AnswerResult>(&peer, WireMethod::DroneAnswer, &answer).await,
        AnswerResult::Resolved
    );
    assert_eq!(
        request::<_, AnswerResult>(&peer, WireMethod::DroneAnswer, &answer).await,
        AnswerResult::AlreadyResolved
    );
    answer.answer = serde_json::to_value(EscalationAnswer::Text("no".into())).unwrap();
    assert_eq!(
        request::<_, AnswerResult>(&peer, WireMethod::DroneAnswer, &answer).await,
        AnswerResult::Conflict
    );
    assert_eq!(peer.launcher.answers.lock().unwrap().len(), 1);
}

pub(super) async fn answer_stale_attempt_rejected() {
    use noko_mesh::rpc::{AnswerParams, WireMethod};
    let peer = EndpointFixture::new().await;
    let task = peer.params().task_id;
    peer.store.lock().await.admit(&task, 2, 1).unwrap();
    let answer = AnswerParams {
        task_id: task,
        attempt_id: 1,
        request_id: "request".into(),
        answer: serde_json::to_value(noko_orchestrator::state::EscalationAnswer::Text(
            "yes".into(),
        ))
        .unwrap(),
        epoch: peer.epoch,
    };
    assert_eq!(
        request::<_, AnswerResult>(&peer, WireMethod::DroneAnswer, answer).await,
        AnswerResult::StaleAttempt
    );
    assert!(peer.launcher.answers.lock().unwrap().is_empty());
}

pub(super) async fn cancel_queued_immediate_ack() {
    use noko_mesh::rpc::{CancelParams, WireMethod};
    let peer = EndpointFixture::new().await;
    let task = peer.params().task_id;
    peer.store.lock().await.admit(&task, 1, 1).unwrap();
    let cancel = CancelParams {
        task_id: task,
        attempt_id: 1,
        epoch: peer.epoch,
    };
    assert!(matches!(
        request::<_, CancelResult>(&peer, WireMethod::DroneCancel, cancel).await,
        CancelResult::CancelAck { .. }
    ));
    assert_eq!(
        peer.store.lock().await.admit("another", 1, 1).unwrap(),
        DelegateAck::Accepted
    );
}

pub(super) async fn cancel_unknown_task() {
    use noko_mesh::rpc::{CancelParams, WireMethod};
    let peer = EndpointFixture::new().await;
    let cancel = CancelParams {
        task_id: peer.params().task_id,
        attempt_id: 1,
        epoch: peer.epoch,
    };
    assert_eq!(
        request::<_, CancelResult>(&peer, WireMethod::DroneCancel, cancel).await,
        CancelResult::UnknownTask
    );
}

impl EndpointFixture {
    // Public bundle staging rejects the slash in MeshTaskId. Seed the durable
    // binding and canonical bytes directly until that integration is repaired.
    pub fn seed_staged_bundle(&self, request: &mut noko_mesh::rpc::DelegateParams) {
        use noko_mesh::bundle::WorkflowBundle;
        let bundle = WorkflowBundle {
            workflow: json!({"id":"turn-generate-workflow","nodes":[{"id":"agent","kind":"agent","agentSandbox":"read-only","prompt":"{{variables.prompt}}","agentToolPolicy":{"preset":"none"}}]}),
            payloads: Default::default(),
        };
        let bytes = bundle.canonical_bytes().unwrap();
        request.workflow_sha256 = bundle.digest().unwrap();
        let root = self._dirs.1.path().join("private");
        let path = root.join("mesh/bundles");
        std::fs::create_dir_all(&path).unwrap();
        std::fs::write(
            path.join(format!("{}.json", request.workflow_sha256)),
            bytes,
        )
        .unwrap();
        let database = db::open(&root.join("mesh/mesh.sqlite"), &noko_clock::SystemClock).unwrap();
        database.connection().execute(
            "INSERT INTO bundle_cache (digest, peer, epoch, topic, task, attempt) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            rusqlite::params![request.workflow_sha256, "main", i64::try_from(request.epoch).unwrap(), request.topic_id, request.task_id, i64::try_from(request.attempt_id).unwrap()],
        ).unwrap();
    }
}

pub(super) async fn delegate_accepted_persisted_before_reply() {
    let peer = EndpointFixture::new().await;
    let mut req = peer.params();
    peer.seed_staged_bundle(&mut req);
    let ack: DelegateAck =
        serde_json::from_value(peer.delegate(req.clone()).await.unwrap()).unwrap();
    assert_eq!(ack, DelegateAck::Accepted);
    assert!(
        peer.store
            .lock()
            .await
            .existing(&req.task_id)
            .unwrap()
            .is_some()
    );
}

pub(super) async fn duplicate_delegate_in_flight_no_second_execution() {
    use noko_mesh::rpc::{CancelParams, WireMethod};
    use std::sync::atomic::Ordering;
    let launcher = std::sync::Arc::new(super::lifecycle::BlockingLauncher::default());
    let peer = EndpointFixture::with_launcher(Some(launcher.clone())).await;
    let mut req = peer.params();
    peer.seed_staged_bundle(&mut req);
    let first: DelegateAck =
        serde_json::from_value(peer.delegate(req.clone()).await.unwrap()).unwrap();
    assert_eq!(first, DelegateAck::Accepted);
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        launcher.started.notified(),
    )
    .await
    .unwrap();
    let duplicate: DelegateAck =
        serde_json::from_value(peer.delegate(req.clone()).await.unwrap()).unwrap();
    assert_eq!(duplicate, DelegateAck::DuplicateInFlight);
    assert_eq!(launcher.launches.load(Ordering::SeqCst), 1);
    let connection = peer.main.clone();
    let cancel = CancelParams {
        task_id: req.task_id,
        attempt_id: req.attempt_id,
        epoch: peer.epoch,
    };
    let task = tokio::spawn(async move {
        connection
            .request(
                WireMethod::DroneCancel,
                serde_json::to_value(cancel).unwrap(),
            )
            .await
            .unwrap()
    });
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        launcher.cancelled.notified(),
    )
    .await
    .unwrap();
    launcher.release.notify_one();
    let result = tokio::time::timeout(std::time::Duration::from_secs(5), task)
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(
        serde_json::from_value::<CancelResult>(result).unwrap(),
        CancelResult::CancelAck { .. }
    ));
    assert_eq!(launcher.launches.load(Ordering::SeqCst), 1);
}

pub(super) async fn admission_never_exceeds_slots_concurrent() {
    let launcher = std::sync::Arc::new(super::lifecycle::BlockingLauncher::default());
    let peer = EndpointFixture::with_launcher(Some(launcher.clone())).await;
    let mut requests = Vec::new();
    for _ in 0..8 {
        let mut req = peer.params();
        peer.seed_staged_bundle(&mut req);
        requests.push(req);
    }
    let mut tasks = tokio::task::JoinSet::new();
    for request in requests {
        let connection = peer.main.clone();
        tasks.spawn(async move {
            let task = request.task_id.clone();
            let response = connection
                .request(
                    noko_mesh::rpc::WireMethod::DroneDelegate,
                    serde_json::to_value(request).unwrap(),
                )
                .await
                .unwrap();
            (
                task,
                serde_json::from_value::<DelegateAck>(response).unwrap(),
            )
        });
    }
    let mut accepted = Vec::new();
    let mut rejected = 0;
    while let Some(result) = tasks.join_next().await {
        match result.unwrap() {
            (task, DelegateAck::Accepted) => accepted.push(task),
            (_, DelegateAck::Rejected(RejectReason::Overloaded)) => rejected += 1,
            (_, other) => panic!("unexpected admission: {other:?}"),
        }
    }
    assert_eq!((accepted.len(), rejected), (1, 7));
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        launcher.started.notified(),
    )
    .await
    .unwrap();
    let connection = peer.main.clone();
    let cancel = noko_mesh::rpc::CancelParams {
        task_id: accepted.pop().unwrap(),
        attempt_id: 1,
        epoch: peer.epoch,
    };
    let cancellation = tokio::spawn(async move {
        connection
            .request(
                noko_mesh::rpc::WireMethod::DroneCancel,
                serde_json::to_value(cancel).unwrap(),
            )
            .await
            .unwrap()
    });
    tokio::time::timeout(
        std::time::Duration::from_secs(5),
        launcher.cancelled.notified(),
    )
    .await
    .unwrap();
    launcher.release.notify_one();
    let response = tokio::time::timeout(std::time::Duration::from_secs(5), cancellation)
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(
        serde_json::from_value::<CancelResult>(response).unwrap(),
        CancelResult::CancelAck { .. }
    ));
}

pub(super) async fn overloaded_rejected() {
    let peer = EndpointFixture::new().await;
    let existing = peer.params();
    peer.store
        .lock()
        .await
        .admit(&existing.task_id, 1, 1)
        .unwrap();
    let mut req = peer.params();
    peer.seed_staged_bundle(&mut req);
    let result: DelegateAck = serde_json::from_value(peer.delegate(req).await.unwrap()).unwrap();
    assert_eq!(result, DelegateAck::Rejected(RejectReason::Overloaded));
}

#[tokio::test]
async fn wait_user_timeout_over_delegate_endpoint() {
    use noko_mesh::{outbox::OutboxOp, rpc::ResultParams};
    use std::sync::Arc;
    let peer = EndpointFixture::with_launcher(Some(Arc::new(super::BlockingLauncher))).await;
    let mut request = peer.params();
    request.wait_user_timeout_s = 0;
    peer.seed_staged_bundle(&mut request);
    let ack: DelegateAck = serde_json::from_value(peer.delegate(request).await.unwrap()).unwrap();
    assert_eq!(ack, DelegateAck::Accepted);
    let result = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            if let Some(entry) = peer
                .outbox
                .lock()
                .await
                .due("main", i64::MAX, 10)
                .unwrap()
                .into_iter()
                .find(|entry| entry.key.op == OutboxOp::DroneResult)
            {
                break serde_json::from_str::<ResultParams>(&entry.payload_json).unwrap();
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(result.receipt.status, "WaitUserTimeout");
}

struct ProgressSink(tokio::sync::mpsc::UnboundedSender<noko_mesh::rpc::ProgressNotification>);
impl noko_mesh::transport::InboundHandler for ProgressSink {
    fn handle(
        &self,
        ctx: noko_mesh::transport::InboundCtx,
    ) -> noko_mesh::identity::BoxFuture<'_, Result<serde_json::Value, noko_mesh::rpc::RpcError>>
    {
        Box::pin(async move {
            assert_eq!(ctx.method, noko_mesh::rpc::WireMethod::DroneProgress);
            self.0
                .send(serde_json::from_value(ctx.params).unwrap())
                .unwrap();
            Ok(serde_json::Value::Null)
        })
    }
}

#[tokio::test]
async fn mesh_progress_loopback_online_and_offline() {
    use noko_mesh::delegate_sub::{MeshProgress, SubSignalContext, handle_sub_signal};
    use noko_orchestrator::launcher::DroneSignal;
    use std::sync::Arc;
    let peer = EndpointFixture::new().await;
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let connection = peer.main.clone();
    let serve = tokio::spawn(async move {
        let _ = connection.serve_inbound(Arc::new(ProgressSink(tx))).await;
    });
    let redactor = noko_redact::Redactor::new();
    let task = peer.params().task_id;
    let progress = MeshProgress(peer.sub.clone());
    let context = SubSignalContext {
        task: &task,
        attempt: 1,
        target: "main",
        epoch: peer._guards.1.epoch,
        now_ms: 0,
        outbox_capacity: 1,
        wait_user_timeout_ms: 1,
        redactor: &redactor,
        progress: Some(&progress),
    };
    handle_sub_signal(
        &mut *peer.store.lock().await,
        &context,
        DroneSignal::Progress {
            seq: 7,
            step: Some("step".into()),
            elapsed_ms: 15,
        },
    )
    .await
    .unwrap();
    let received = tokio::time::timeout(std::time::Duration::from_secs(3), rx.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(received.seq, 7);
    assert_eq!(received.task_id, task);
    serve.abort();
    let _ = serve.await;
    drop(peer);
    // Progress after the Main has gone away is best effort and never queued.
    let store_dir = tempfile::tempdir().unwrap();
    let mut store = super::store(&store_dir);
    tokio::time::timeout(
        std::time::Duration::from_secs(3),
        handle_sub_signal(
            &mut store,
            &context,
            DroneSignal::Progress {
                seq: 8,
                step: None,
                elapsed_ms: 20,
            },
        ),
    )
    .await
    .unwrap()
    .unwrap();
}

#[tokio::test]
async fn queued_cancel_and_failed_output_commit_release_slots() {
    use noko_mesh::rpc::{CancelParams, WireMethod};
    use std::{sync::Arc, time::Duration};

    let launcher = Arc::new(super::lifecycle::BlockingLauncher::default());
    let peer = EndpointFixture::with_launcher(Some(launcher.clone())).await;
    let output_db = noko_orchestrator::db::open(
        &peer._dirs.1.path().join("private/orchestrator.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    output_db.connection().execute_batch(
        "CREATE TRIGGER reject_output BEFORE INSERT ON outputs BEGIN SELECT RAISE(FAIL, 'injected output failure'); END;",
    ).unwrap();

    let queued = peer.params();
    assert_eq!(
        peer.store
            .lock()
            .await
            .admit(&queued.task_id, 1, 1)
            .unwrap(),
        DelegateAck::Accepted
    );
    let cancel = CancelParams {
        task_id: queued.task_id.clone(),
        attempt_id: 1,
        epoch: peer.epoch,
    };
    let response = tokio::time::timeout(
        Duration::from_secs(5),
        request::<_, CancelResult>(&peer, WireMethod::DroneCancel, cancel),
    )
    .await
    .unwrap();
    assert!(matches!(response, CancelResult::CancelAck { .. }));

    // Simulate the admitted supervisor being scheduled after the queued cancel.
    use noko_mesh::delegate_sub::{NoWorkspace, SubSupervisorContext, supervise_admitted};
    use noko_orchestrator::caps::{
        Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowOrigin, WorkspaceSnapshot,
    };
    let drone = queued
        .task_id
        .parse::<noko_mesh::ids::MeshTaskId>()
        .unwrap()
        .drone;
    let plan = ResolvedLaunchPlan {
        payloads: Default::default(),
        drone_id: drone,
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        definition: json!({}),
        definition_sha256: "0".repeat(64),
        params: json!({}),
        caps: Default::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    let redactor = noko_redact::Redactor::new();
    let ctx = SubSupervisorContext {
        store: &peer.store,
        outputs: &peer.outputs,
        launcher: launcher.as_ref(),
        workspace: &NoWorkspace,
        task: &queued.task_id,
        target: "main",
        epoch: peer.epoch,
        wait_user_timeout_ms: 1000,
        outbox_capacity: 1,
        redactor: &redactor,
        progress: None,
    };
    assert!(
        supervise_admitted(&ctx, &plan, tokio_util::sync::CancellationToken::new())
            .await
            .is_err()
    );

    let mut running = peer.params();
    peer.seed_staged_bundle(&mut running);
    let ack: DelegateAck =
        serde_json::from_value(peer.delegate(running.clone()).await.unwrap()).unwrap();
    assert_eq!(ack, DelegateAck::Accepted);
    tokio::time::timeout(Duration::from_secs(5), launcher.started.notified())
        .await
        .unwrap();
    let connection = peer.main.clone();
    let cancel = CancelParams {
        task_id: running.task_id,
        attempt_id: 1,
        epoch: peer.epoch,
    };
    let cancellation = tokio::spawn(async move {
        connection
            .request(
                WireMethod::DroneCancel,
                serde_json::to_value(cancel).unwrap(),
            )
            .await
            .unwrap()
    });
    tokio::time::timeout(Duration::from_secs(5), launcher.cancelled.notified())
        .await
        .unwrap();
    launcher.release.notify_one();
    let response = tokio::time::timeout(Duration::from_secs(5), cancellation)
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(
        serde_json::from_value::<CancelResult>(response).unwrap(),
        CancelResult::CancelAck { .. }
    ));
    assert_eq!(
        peer.store.lock().await.admit("another", 1, 1).unwrap(),
        DelegateAck::Accepted
    );
    let count: i64 = output_db
        .connection()
        .query_row("SELECT COUNT(*) FROM outputs", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
}
