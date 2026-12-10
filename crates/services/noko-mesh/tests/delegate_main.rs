use noko_mesh::{
    db,
    delegate_main::{MainFenceEvent, MainFencePhase, MainFenceStore},
};

fn store(dir: &tempfile::TempDir) -> MainFenceStore {
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    MainFenceStore::new(db::open(&path, &noko_clock::SystemClock).unwrap()).unwrap()
}

#[test]
fn fence_survives_reopening_database() {
    let dir = tempfile::tempdir().unwrap();
    let mut fence = store(&dir);
    let pending = fence
        .transition("task", MainFenceEvent::DispatchTo("node-a".into()))
        .unwrap();
    drop(fence);
    assert_eq!(store(&dir).get("task").unwrap(), pending);
}

#[test]
fn cancelled_ack_releases_matching_reservation() {
    let dir = tempfile::tempdir().unwrap();
    let mut fence = store(&dir);
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler = noko_mesh::scheduler::MeshScheduler::open(&path).unwrap();
    scheduler.reserve("peer", "task", 0).unwrap();
    fence
        .transition("task", MainFenceEvent::DispatchTo("peer".into()))
        .unwrap();
    fence
        .transition("task", MainFenceEvent::RequestCancel)
        .unwrap();
    fence
        .transition("task", MainFenceEvent::AckCancelled("peer".into(), 1))
        .unwrap();
    let count: i64 = rusqlite::Connection::open(path)
        .unwrap()
        .query_row("SELECT COUNT(*) FROM reservations", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

#[tokio::test]
async fn cancel_then_redispatch_fresh_attempt() {
    use noko_mesh::delegate_main::flush_main_outbox;
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let mut plan = plan();
    let task = format!("main/{}", plan.drone_id);
    assert!(main.delegate(&plan, "first").await.is_err());
    main.cancel_remote(plan.drone_id, plan.attempt)
        .await
        .unwrap();
    assert_eq!(
        store(&dir).get(&task).unwrap().phase,
        MainFencePhase::Cancelling("first".into(), 1)
    );
    let mut queue = noko_mesh::outbox::Outbox::with_defaults(
        db::open(&path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    assert_eq!(
        flush_main_outbox(
            &mut queue,
            &mut store(&dir),
            &TestTransport(true),
            "first",
            0,
            10
        )
        .await
        .unwrap(),
        1
    );
    assert_eq!(
        store(&dir).get(&task).unwrap().phase,
        MainFencePhase::Unplaced
    );
    plan.attempt = 2_u64.try_into().unwrap();
    assert!(main.delegate(&plan, "second").await.is_err());
    assert_eq!(
        store(&dir).get(&task).unwrap().phase,
        MainFencePhase::PendingAck("second".into(), 2)
    );
}

#[test]
fn fence_accepts_completion_during_pending_or_cancelling() {
    let dir = tempfile::tempdir().unwrap();
    let mut fence = store(&dir);
    for task in ["pending", "cancelling"] {
        fence
            .transition(task, MainFenceEvent::DispatchTo("node".into()))
            .unwrap();
        if task == "cancelling" {
            fence
                .transition(task, MainFenceEvent::RequestCancel)
                .unwrap();
        }
        let complete = fence
            .transition(task, MainFenceEvent::Complete("node".into(), 1))
            .unwrap();
        assert_eq!(complete.phase, MainFencePhase::Terminal("node".into(), 1));
        assert_eq!(
            fence
                .transition(task, MainFenceEvent::DispatchTo("other".into()))
                .unwrap(),
            complete
        );
    }
}

#[test]
fn concurrent_dispatches_share_one_persisted_attempt() {
    let dir = tempfile::tempdir().unwrap();
    drop(store(&dir));
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let barrier = std::sync::Arc::new(std::sync::Barrier::new(8));
    let workers: Vec<_> = (0..8)
        .map(|i| {
            let path = path.clone();
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                let db = db::open(&path, &noko_clock::SystemClock).unwrap();
                let mut fence = MainFenceStore::new(db).unwrap();
                barrier.wait();
                fence
                    .transition("task", MainFenceEvent::DispatchTo(format!("node-{i}")))
                    .unwrap()
            })
        })
        .collect();
    let results: Vec<_> = workers
        .into_iter()
        .map(|worker| worker.join().unwrap())
        .collect();
    assert!(results.iter().all(|state| *state == results[0]));
    assert_eq!(results[0].next_attempt_id, 2);
    assert!(matches!(results[0].phase, MainFencePhase::PendingAck(_, 1)));
    assert_eq!(store(&dir).get("task").unwrap(), results[0]);
}

#[test]
fn result_artifact_verification_checks_digest_and_binding() {
    use noko_mesh::{
        delegate_main::verify_result_artifact,
        framing::{ArtifactHeader, ArtifactPurpose},
    };
    let header = ArtifactHeader {
        purpose: ArtifactPurpose::Output,
        task_id: "task".into(),
        attempt_id: 7,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".into(),
        byte_len: 3,
        media_type: "text/plain".into(),
    };
    assert!(verify_result_artifact(&header, "task", 7, b"abc").is_ok());
    assert!(verify_result_artifact(&header, "task", 7, b"abd").is_err());
    assert!(verify_result_artifact(&header, "task", 7, b"ab").is_err());
    assert!(verify_result_artifact(&header, "other", 7, b"abc").is_err());
    assert!(verify_result_artifact(&header, "task", 8, b"abc").is_err());
    let mut wrong_purpose = header;
    wrong_purpose.purpose = ArtifactPurpose::Patch;
    assert!(verify_result_artifact(&wrong_purpose, "task", 7, b"abc").is_err());
}

struct TestTransport(bool);

impl noko_mesh::delegate_main::MainOutboxTransport for TestTransport {
    fn cancel<'a>(
        &'a self,
        _: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::CancelResult>> {
        Box::pin(async move {
            if self.0 {
                Ok(noko_mesh::rpc::CancelResult::CancelAck { stopped_at_ms: 1 })
            } else {
                Err(std::io::Error::other("offline"))
            }
        })
    }
    fn answer<'a>(
        &'a self,
        _: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::AnswerResult>> {
        Box::pin(async move {
            if self.0 {
                Ok(noko_mesh::rpc::AnswerResult::Resolved)
            } else {
                Err(std::io::Error::other("offline"))
            }
        })
    }
}

#[tokio::test]
async fn outbox_retries_offline_cancel_until_confirmed() {
    use noko_mesh::{
        delegate_main::flush_main_outbox,
        outbox::{Entry, Outbox, OutboxKey, OutboxOp},
    };
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let mut fence = store(&dir);
    fence
        .transition("task", MainFenceEvent::DispatchTo("peer".into()))
        .unwrap();
    fence
        .transition("task", MainFenceEvent::RequestCancel)
        .unwrap();
    let mut queue =
        Outbox::with_defaults(db::open(&path, &noko_clock::SystemClock).unwrap()).unwrap();
    let entry = Entry::new(
        OutboxKey {
            target_env: "peer".into(),
            task_id: "task".into(),
            attempt_id: "1".into(),
            op: OutboxOp::DroneCancel,
            request_id: String::new(),
        },
        "{}".into(),
        0,
    );
    queue.enqueue(&entry).unwrap();
    assert_eq!(
        flush_main_outbox(&mut queue, &mut fence, &TestTransport(false), "peer", 0, 10)
            .await
            .unwrap(),
        0
    );
    assert_eq!(
        fence.get("task").unwrap().phase,
        MainFencePhase::Cancelling("peer".into(), 1)
    );
    assert_eq!(queue.due("peer", 1000, 10).unwrap().len(), 1);
    assert_eq!(
        flush_main_outbox(
            &mut queue,
            &mut fence,
            &TestTransport(true),
            "peer",
            1000,
            10
        )
        .await
        .unwrap(),
        1
    );
    assert_eq!(fence.get("task").unwrap().phase, MainFencePhase::Unplaced);
    assert!(queue.due("peer", i64::MAX, 10).unwrap().is_empty());
}

fn plan() -> noko_orchestrator::caps::ResolvedLaunchPlan {
    use noko_orchestrator::caps::{
        Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin, WorkspaceSnapshot,
    };
    ResolvedLaunchPlan {
        payloads: Default::default(),
        drone_id: uuid::Uuid::now_v7().try_into().unwrap(),
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        definition: serde_json::json!({}),
        definition_sha256: "0".repeat(64),
        params: serde_json::json!({}),
        caps: WorkflowCaps::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    }
}

struct FailedSend {
    path: std::path::PathBuf,
    calls: std::sync::atomic::AtomicUsize,
}
impl noko_mesh::delegate_main::MainSession for FailedSend {
    fn delegate<'a>(
        &'a self,
        task: &'a str,
        _: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        _: &'a noko_mesh::delegate_main::WorkspaceArtifacts,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::DelegateAck>> {
        Box::pin(async move {
            let fence =
                MainFenceStore::new(db::open(&self.path, &noko_clock::SystemClock).unwrap())
                    .unwrap();
            assert_eq!(
                fence.get(task).unwrap().phase,
                MainFencePhase::PendingAck("peer".into(), 1)
            );
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Err(std::io::Error::other("lost acknowledgement"))
        })
    }
}

#[tokio::test]
async fn fence_persisted_before_send() {
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let session = std::sync::Arc::new(FailedSend {
        path,
        calls: std::sync::atomic::AtomicUsize::new(0),
    });
    main.set_session("peer".into(), session.clone()).unwrap();
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    assert_eq!(session.calls.load(std::sync::atomic::Ordering::SeqCst), 3);
    assert_eq!(
        store(&dir)
            .get(&format!("main/{}", plan.drone_id))
            .unwrap()
            .phase,
        MainFencePhase::PendingAck("peer".into(), 1)
    );
}

#[tokio::test]
async fn lost_ack_retries_same_node_no_spillover() {
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let session = std::sync::Arc::new(FailedSend {
        path,
        calls: std::sync::atomic::AtomicUsize::new(0),
    });
    main.set_session("peer".into(), session.clone()).unwrap();
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    assert_eq!(session.calls.load(std::sync::atomic::Ordering::SeqCst), 3);
    assert!(main.delegate(&plan, "other").await.is_err());
    assert!(main.delegate(&plan, "peer").await.is_err());
    assert_eq!(session.calls.load(std::sync::atomic::Ordering::SeqCst), 6);
    let state = store(&dir).get(&format!("main/{}", plan.drone_id)).unwrap();
    assert_eq!(state.phase, MainFencePhase::PendingAck("peer".into(), 1));
    assert_eq!(state.next_attempt_id, 2);
}

#[tokio::test]
async fn answer_buffered_in_main_outbox_when_offline() {
    use noko_orchestrator::{launcher::RemoteDroneExecutor, state::EscalationAnswer};
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    main.deliver_answer(
        plan.drone_id,
        plan.attempt,
        "request".parse().unwrap(),
        EscalationAnswer::Text("answer".into()),
    )
    .await
    .unwrap();
    let queue = noko_mesh::outbox::Outbox::with_defaults(
        db::open(&path, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let due = queue.due("peer", 0, 10).unwrap();
    assert_eq!(due.len(), 1);
    assert_eq!(due[0].key.op, noko_mesh::outbox::OutboxOp::DroneAnswer);
    assert_eq!(due[0].key.request_id, "request");
}

struct ResultFixture {
    dir: tempfile::TempDir,
    main: noko_mesh::delegate_main::MainDelegator,
    plan: noko_orchestrator::caps::ResolvedLaunchPlan,
    outputs: noko_orchestrator::output_ref::OutputStore,
    receipt: noko_orchestrator::receipt::DroneCompletionReceipt,
    header: noko_mesh::framing::ArtifactHeader,
    ingress: noko_mesh::ingress::MeshIngress,
    phase: noko_mesh::ingress::ConnPhase,
    binding: noko_mesh::ingress::PeerBinding,
}

async fn result_fixture() -> ResultFixture {
    result_fixture_with_workspace(std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace)).await
}

async fn result_fixture_with_workspace(
    workspace: std::sync::Arc<dyn noko_mesh::delegate_main::WorkspaceExporter>,
) -> ResultFixture {
    use noko_mesh::{
        framing::{ArtifactHeader, ArtifactPurpose, StreamClass},
        ingress::MeshIngress,
        rpc::{NodeRole, WireMethod},
    };
    use noko_orchestrator::{
        launcher::RemoteDroneExecutor,
        output_ref::OutputStore,
        receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    };
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::open(&dir.path().join("reservations.sqlite")).unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        workspace,
    );
    let plan = plan();
    assert!(main.delegate(&plan, "peer").await.is_err());
    let outputs = OutputStore::open(
        &root,
        noko_orchestrator::db::open(&root.join("orchestrator.sqlite"), &noko_clock::SystemClock)
            .unwrap(),
    )
    .unwrap();
    let receipt = DroneCompletionReceipt {
        drone_id: plan.drone_id,
        topic: plan.topic.clone(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifact_count: 0,
        output_ref: uuid::Uuid::now_v7().try_into().unwrap(),
    };
    let header = ArtifactHeader {
        purpose: ArtifactPurpose::Output,
        task_id: format!("main/{}", plan.drone_id),
        attempt_id: 1,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".into(),
        byte_len: 3,
        media_type: "text/plain".into(),
    };
    let ingress = MeshIngress {
        peer_authenticated: true,
        session_ready: true,
        negotiated_v2: true,
        sender_role: NodeRole::Sub,
        receiver_role: NodeRole::Main,
        method: WireMethod::DroneResult,
        stream_class: StreamClass::Task,
        hop_count: 0,
        msg_epoch: 1,
        known_epoch: 1,
    };
    let phase = noko_mesh::ingress::ConnPhase::Ready {
        version: 2,
        peer_env: "peer".into(),
        peer_bot: "bot".into(),
        peer_epoch: 1,
    };
    let binding = noko_mesh::ingress::PeerBinding {
        env_id: "peer".into(),
        active_bot: Some("bot".into()),
        known_epoch: 1,
    };
    ResultFixture {
        dir,
        main,
        plan,
        outputs,
        receipt,
        header,
        ingress,
        phase,
        binding,
    }
}

#[tokio::test]
async fn result_digest_mismatch_not_committed() {
    let ResultFixture {
        dir,
        main,
        plan,
        mut outputs,
        receipt,
        header,
        ingress,
        phase,
        binding,
    } = result_fixture().await;
    let session = noko_mesh::delegate_main::InboundSession {
        ingress: &ingress,
        phase: &phase,
        binding: &binding,
    };
    assert!(
        main.commit_result(
            &session,
            1,
            None,
            &header,
            b"abd",
            &plan.topic,
            receipt.clone(),
            &mut outputs
        )
        .await
        .is_err()
    );
    assert_eq!(
        store(&dir).get(&header.task_id).unwrap().phase,
        MainFencePhase::PendingAck("peer".into(), 1)
    );
    assert!(
        outputs
            .issue_receipt(plan.drone_id, plan.attempt)
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
async fn result_committed_once_duplicate_acked() {
    use noko_mesh::rpc::ResultAck;
    let ResultFixture {
        dir,
        main,
        plan,
        mut outputs,
        receipt,
        header,
        ingress,
        phase,
        binding,
    } = result_fixture().await;
    let session = noko_mesh::delegate_main::InboundSession {
        ingress: &ingress,
        phase: &phase,
        binding: &binding,
    };
    assert_eq!(
        main.commit_result(
            &session,
            1,
            None,
            &header,
            b"abc",
            &plan.topic,
            receipt.clone(),
            &mut outputs
        )
        .await
        .unwrap(),
        ResultAck::Committed
    );
    assert_eq!(
        main.commit_result(
            &session,
            1,
            None,
            &header,
            b"abc",
            &plan.topic,
            receipt,
            &mut outputs
        )
        .await
        .unwrap(),
        ResultAck::Duplicate
    );
    assert_eq!(
        store(&dir).get(&header.task_id).unwrap().phase,
        MainFencePhase::Terminal("peer".into(), 1)
    );
}

struct UnusedBuilder;
impl noko_mesh::node::DelegateRequestBuilder for UnusedBuilder {
    fn build(
        &self,
        _: &str,
        _: &noko_orchestrator::caps::ResolvedLaunchPlan,
        _: &noko_mesh::delegate_main::WorkspaceArtifacts,
        _: u64,
    ) -> std::io::Result<(
        noko_mesh::bundle::WorkflowBundle,
        noko_mesh::rpc::DelegateParams,
    )> {
        Err(std::io::Error::other("unused"))
    }
}

#[tokio::test]
async fn main_adapter_commits_result_and_rejects_patch() {
    use noko_mesh::{
        node::MainDelegateAdapter,
        rpc::{DelegatedReceipt, NodeRole, ResultParams, WireMethod},
        transport::{InboundCtx, InboundHandler},
    };
    use noko_orchestrator::state::{DroneRecord, DroneState, DroneStore, Placement};
    use std::sync::{Arc, Mutex};
    let f = result_fixture().await;
    let root = f.dir.path().canonicalize().unwrap().join("private");
    let handshake =
        noko_mesh::handshake::HandshakeStore::open(&root, NodeRole::Main, "main").unwrap();
    handshake
        .enroll_peer("peer", &"peer-id".parse().unwrap(), NodeRole::Sub)
        .unwrap();
    let mesh_db = db::open(&root.join("mesh/mesh.sqlite"), &noko_clock::SystemClock).unwrap();
    mesh_db
        .connection()
        .execute(
            "UPDATE peer_bindings SET active_bot='bot', known_epoch=1 WHERE env_id='peer'",
            [],
        )
        .unwrap();
    let drones = DroneStore::new(
        noko_orchestrator::db::open(&root.join("orchestrator.sqlite"), &noko_clock::SystemClock)
            .unwrap(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    drones
        .create(&DroneRecord {
            id: f.plan.drone_id,
            topic: f.plan.topic.clone(),
            attempt: f.plan.attempt,
            state: DroneState::Running,
            placement: Placement::Remote {
                env_id: "peer".into(),
            },
            origin: f.plan.origin,
            launch_digest: f.plan.digest.clone(),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: String::new(),
            updated_at: String::new(),
        })
        .unwrap();
    let (signals, mut receiver) = tokio::sync::mpsc::unbounded_channel();
    let adapter = MainDelegateAdapter {
        delegator: Arc::new(f.main),
        builder: Arc::new(UnusedBuilder),
        handshake,
        drones: Mutex::new(drones),
        epoch: 1,
        signals,
        outputs: tokio::sync::Mutex::new(f.outputs),
        result_artifacts: {
            let mut staging = noko_mesh::node::artifact_staging::ArtifactStaging::default();
            staging
                .insert_verified(
                    ("peer".into(), 1, f.header.task_id.clone(), 1, 0),
                    f.header.clone(),
                    b"abc".to_vec(),
                )
                .unwrap();
            Arc::new(Mutex::new(staging))
        },
    };
    let mut params = ResultParams {
        task_id: f.header.task_id.clone(),
        attempt_id: 1,
        receipt: DelegatedReceipt {
            status: "Completed".into(),
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
        },
        output: f.header.clone(),
        patch: Some(f.header.clone()),
        epoch: 1,
    };
    let request = |params: &ResultParams| InboundCtx {
        connection_id: uuid::Uuid::now_v7(),
        session: f.phase.clone(),
        class: noko_mesh::framing::StreamClass::Task,
        method: WireMethod::DroneResult,
        params: serde_json::to_value(params).unwrap(),
        artifact: None,
    };
    assert!(adapter.handle(request(&params)).await.is_err());
    params.patch = None;
    let held = adapter.outputs.lock().await;
    let (first, second, ()) = tokio::join!(
        adapter.handle(request(&params)),
        adapter.handle(request(&params)),
        async {
            let mut other = f.header.clone();
            other.task_id = "other-task".into();
            tokio::time::timeout(
                std::time::Duration::from_secs(1),
                noko_mesh::node::artifact_staging::receive(
                    &adapter.result_artifacts,
                    ("peer".into(), 1, other.task_id.clone(), 1, 0),
                    other,
                    &b"abc"[..],
                ),
            )
            .await
            .unwrap()
            .unwrap();
            assert_eq!(
                adapter
                    .result_artifacts
                    .lock()
                    .unwrap()
                    .staged_lengths()
                    .len(),
                2
            );
            drop(held);
        },
    );
    let first: noko_mesh::rpc::ResultAck = serde_json::from_value(first.unwrap()).unwrap();
    let second: noko_mesh::rpc::ResultAck = serde_json::from_value(second.unwrap()).unwrap();
    assert!(matches!(
        (first, second),
        (
            noko_mesh::rpc::ResultAck::Committed,
            noko_mesh::rpc::ResultAck::Duplicate
        ) | (
            noko_mesh::rpc::ResultAck::Duplicate,
            noko_mesh::rpc::ResultAck::Committed
        )
    ));
    assert!(matches!(
        receiver.recv().await.unwrap().2,
        noko_orchestrator::launcher::DroneSignal::Event(
            noko_orchestrator::state::DroneEvent::CompleteOk
        )
    ));
    assert!(receiver.try_recv().is_err());
    assert_eq!(
        adapter.result_artifacts.lock().unwrap().staged_lengths(),
        vec![3]
    );
    let mut staging = adapter.result_artifacts.lock().unwrap();
    staging.set_max_artifact_bytes(3).unwrap();
}

#[tokio::test]
async fn lean_md_vectors_result_commit() {
    // vector_md_25 and vector_md_26 are Sub admission vectors, covered in lean_vectors_sub.rs.
    // vector_md_27: rejected digest leaves no receipt; a valid result commits once.
    use noko_mesh::rpc::ResultAck;
    let ResultFixture {
        dir: _dir,
        main,
        plan,
        mut outputs,
        receipt,
        header,
        ingress,
        phase,
        binding,
    } = result_fixture().await;
    let session = noko_mesh::delegate_main::InboundSession {
        ingress: &ingress,
        phase: &phase,
        binding: &binding,
    };
    assert!(
        main.commit_result(
            &session,
            1,
            None,
            &header,
            b"abd",
            &plan.topic,
            receipt.clone(),
            &mut outputs
        )
        .await
        .is_err()
    );
    assert!(
        outputs
            .issue_receipt(plan.drone_id, plan.attempt)
            .unwrap()
            .is_none()
    );
    assert_eq!(
        main.commit_result(
            &session,
            1,
            None,
            &header,
            b"abc",
            &plan.topic,
            receipt.clone(),
            &mut outputs
        )
        .await
        .unwrap(),
        ResultAck::Committed
    );
    assert_eq!(
        main.commit_result(
            &session,
            1,
            None,
            &header,
            b"abc",
            &plan.topic,
            receipt,
            &mut outputs
        )
        .await
        .unwrap(),
        ResultAck::Duplicate
    );
}

struct DelayedAccepted {
    path: std::path::PathBuf,
}

impl noko_mesh::delegate_main::MainSession for DelayedAccepted {
    fn delegate<'a>(
        &'a self,
        task: &'a str,
        _: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        _: &'a noko_mesh::delegate_main::WorkspaceArtifacts,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::DelegateAck>> {
        Box::pin(async move {
            let mut fence =
                MainFenceStore::new(db::open(&self.path, &noko_clock::SystemClock).unwrap())
                    .unwrap();
            fence
                .transition(task, MainFenceEvent::AckRejected("first".into(), 1))
                .unwrap();
            fence
                .transition(task, MainFenceEvent::DispatchTo("second".into()))
                .unwrap();
            Ok(noko_mesh::rpc::DelegateAck::Accepted)
        })
    }
}

#[tokio::test]
async fn delayed_ack_from_old_attempt_ignored() {
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/mesh.sqlite");
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let main = noko_mesh::delegate_main::MainDelegator::new(
        "main".parse().unwrap(),
        store(&dir),
        std::sync::Arc::new(scheduler),
        std::sync::Arc::new(noko_mesh::delegate_main::NoWorkspace),
    );
    main.set_session(
        "first".into(),
        std::sync::Arc::new(DelayedAccepted { path }),
    )
    .unwrap();
    let plan = plan();
    assert!(main.delegate(&plan, "first").await.is_err());
    assert_eq!(
        store(&dir)
            .get(&format!("main/{}", plan.drone_id))
            .unwrap()
            .phase,
        MainFencePhase::PendingAck("second".into(), 2)
    );
}

include!("support/delegate_main_health.rs");

include!("support/delegate_main_placement.rs");

include!("support/delegate_main_results.rs");

#[tokio::test]
async fn detailed_commit_keeps_durable_outcome_on_release_failure() {
    let ResultFixture {
        dir,
        main,
        plan,
        mut outputs,
        receipt,
        header,
        ingress,
        phase,
        binding,
    } = result_fixture().await;
    let db = rusqlite::Connection::open(dir.path().join("reservations.sqlite")).unwrap();
    db.execute_batch("DROP TABLE reservations").unwrap();
    let session = noko_mesh::delegate_main::InboundSession {
        ingress: &ingress,
        phase: &phase,
        binding: &binding,
    };
    let first = main
        .commit_result_detailed(
            &session,
            1,
            None,
            &header,
            b"abc",
            &plan.topic,
            receipt.clone(),
            &mut outputs,
        )
        .await
        .unwrap();
    assert_eq!(first.ack, noko_mesh::rpc::ResultAck::Committed);
    assert!(first.committed_now);
    assert!(first.release_error.is_some());
    db.execute_batch("CREATE TABLE reservations (env TEXT NOT NULL, drone TEXT NOT NULL, expires_at INTEGER NOT NULL, PRIMARY KEY(env, drone));").unwrap();
    let retry = main
        .commit_result_detailed(
            &session,
            1,
            None,
            &header,
            b"abc",
            &plan.topic,
            receipt,
            &mut outputs,
        )
        .await
        .unwrap();
    assert_eq!(retry.ack, noko_mesh::rpc::ResultAck::Duplicate);
    assert!(!retry.committed_now);
    assert!(retry.release_error.is_none());
}
