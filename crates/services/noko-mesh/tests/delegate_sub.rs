use noko_mesh::{
    db,
    delegate_sub::SubTaskStore,
    rpc::{AnswerResult, CancelResult, DelegateAck, RejectReason},
};
use serde_json::json;

fn store(dir: &tempfile::TempDir) -> SubTaskStore {
    SubTaskStore::new(
        db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("private")
                .join("mesh.sqlite"),
            &noko_clock::SystemClock,
        )
        .unwrap(),
    )
    .unwrap()
}

#[test]
fn old_delegate_accepted_persisted_before_reply() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    assert_eq!(s.admit("task", 1, 1).unwrap(), DelegateAck::Accepted);
    drop(s);
    assert_eq!(
        store(&dir).admit("task", 1, 1).unwrap(),
        DelegateAck::DuplicateInFlight
    );
}
#[test]
fn old_duplicate_delegate_in_flight_no_second_execution() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    assert_eq!(s.admit("a", 1, 1).unwrap(), DelegateAck::Accepted);
    assert_eq!(s.admit("a", 1, 1).unwrap(), DelegateAck::DuplicateInFlight);
    assert_eq!(
        s.admit("b", 1, 1).unwrap(),
        DelegateAck::Rejected(RejectReason::Overloaded)
    );
}
#[test]
fn old_replay_terminal_returns_terminal() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    assert!(s.finish("a", 1, "Completed").unwrap());
    assert_eq!(
        s.admit("a", 1, 1).unwrap(),
        DelegateAck::ReplayTerminal {
            status: "Completed".into()
        }
    );
    assert_eq!(s.admit("b", 1, 1).unwrap(), DelegateAck::Accepted);
}
#[test]
fn old_overloaded_rejected() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(
        store(&dir).admit("a", 1, 0).unwrap(),
        DelegateAck::Rejected(RejectReason::Overloaded)
    );
}
#[test]
fn old_answer_resolves_once_conflict_on_different() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    assert!(s.record_request("a", 1, "r").unwrap());
    assert_eq!(
        s.answer("a", 1, "r", &json!("yes")).unwrap(),
        AnswerResult::Resolved
    );
    assert_eq!(
        s.answer("a", 1, "r", &json!("yes")).unwrap(),
        AnswerResult::AlreadyResolved
    );
    assert_eq!(
        s.answer("a", 1, "r", &json!("no")).unwrap(),
        AnswerResult::Conflict
    );
}
#[test]
fn old_answer_stale_attempt_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 2, 1).unwrap();
    assert_eq!(
        s.answer("a", 1, "r", &json!("yes")).unwrap(),
        AnswerResult::StaleAttempt
    );
}
#[test]
fn old_cancel_queued_immediate_ack() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    assert_eq!(
        s.cancel("a", 1, false, 42).unwrap(),
        CancelResult::CancelAck { stopped_at_ms: 42 }
    );
    assert_eq!(s.admit("b", 1, 1).unwrap(), DelegateAck::Accepted);
}
#[test]
fn store_running_cancel_requires_confirmation() {
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    assert!(s.start("a", 1).unwrap());
    assert_eq!(
        s.cancel("a", 1, true, 42).unwrap(),
        CancelResult::CancelPending
    );
    assert_eq!(
        s.cancel("a", 1, false, 42).unwrap(),
        CancelResult::CancelPending
    );
    assert_eq!(
        s.cancel("a", 1, true, 42).unwrap(),
        CancelResult::CancelAck { stopped_at_ms: 42 }
    );
}
#[test]
fn old_cancel_unknown_task() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(
        store(&dir).cancel("a", 1, false, 0).unwrap(),
        CancelResult::UnknownTask
    );
}
#[test]
fn old_admission_never_exceeds_slots_concurrent() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    drop(store(&dir));
    let workers: Vec<_> = (0..12)
        .map(|i| {
            let path = path.clone();
            std::thread::spawn(move || {
                let db = db::open(&path, &noko_clock::SystemClock).unwrap();
                SubTaskStore::new(db)
                    .unwrap()
                    .admit(&format!("task-{i}"), 1, 3)
                    .unwrap()
            })
        })
        .collect();
    let accepted = workers
        .into_iter()
        .map(|w| w.join().unwrap())
        .filter(|result| *result == DelegateAck::Accepted)
        .count();
    assert_eq!(accepted, 3);
}

struct Delivery(bool);
impl noko_mesh::delegate_sub::SubOutboxTransport for Delivery {
    fn escalate<'a>(
        &'a self,
        _entry: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::EscalateResult>> {
        Box::pin(async move {
            if self.0 {
                Ok(noko_mesh::rpc::EscalateResult::Received)
            } else {
                Err(std::io::Error::other("offline"))
            }
        })
    }
    fn result<'a>(
        &'a self,
        _entry: &'a noko_mesh::outbox::Entry,
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::ResultAck>> {
        Box::pin(async move {
            if self.0 {
                Ok(noko_mesh::rpc::ResultAck::Committed)
            } else {
                Err(std::io::Error::other("offline"))
            }
        })
    }
}

#[path = "delegate_sub_support/lifecycle.rs"]
mod lifecycle;

#[tokio::test]
async fn answer_forward_failure_can_retry() {
    lifecycle::answer_failure_retry().await;
}

#[tokio::test]
async fn result_retained_until_ack() {
    lifecycle::result_retained_until_ack().await;
}

#[tokio::test]
async fn cancel_running_ack_after_teardown_only() {
    lifecycle::cancel_running_ack_after_teardown_only().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cancel_running_while_another_workspace_prepares() {
    lifecycle::cancel_running_while_another_workspace_prepares().await;
}

#[tokio::test]
async fn escalation_buffered_in_outbox_while_main_offline() {
    lifecycle::escalation_buffered_in_outbox_while_main_offline().await;
}

#[tokio::test]
async fn launcher_receives_one_answer_for_consecutive_retries() {
    use noko_orchestrator::{launcher::testing::ScriptedLauncher, state::EscalationAnswer};
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    let task = format!("main/{}", uuid::Uuid::now_v7());
    s.admit(&task, 1, 1).unwrap();
    s.record_request(&task, 1, "request").unwrap();
    let launcher = ScriptedLauncher::default();
    let answer = EscalationAnswer::Text("yes".into());
    assert_eq!(
        noko_mesh::delegate_sub::forward_answer_once(
            &mut s,
            &launcher,
            &task,
            1,
            "request",
            answer.clone()
        )
        .await
        .unwrap(),
        AnswerResult::Resolved
    );
    assert_eq!(
        noko_mesh::delegate_sub::forward_answer_once(
            &mut s, &launcher, &task, 1, "request", answer
        )
        .await
        .unwrap(),
        AnswerResult::AlreadyResolved
    );
    assert_eq!(
        noko_mesh::delegate_sub::forward_answer_once(
            &mut s,
            &launcher,
            &task,
            1,
            "request",
            EscalationAnswer::Text("no".into())
        )
        .await
        .unwrap(),
        AnswerResult::Conflict
    );
    assert_eq!(launcher.answers.lock().unwrap().len(), 1);
}

#[test]
fn result_outbox_enqueue_and_slot_release_are_atomic() {
    use noko_mesh::{
        framing::{ArtifactHeader, ArtifactPurpose},
        outbox::{EnqueueOutcome, Entry, Outbox, OutboxKey, OutboxOp},
        rpc::{DelegatedReceipt, ResultParams},
    };
    let dir = tempfile::tempdir().unwrap();
    let mut s = store(&dir);
    s.admit("a", 1, 1).unwrap();
    let output = ArtifactHeader {
        purpose: ArtifactPurpose::Output,
        task_id: "a".into(),
        attempt_id: 1,
        sha256: "0".repeat(64),
        byte_len: 0,
        media_type: "text/plain".into(),
    };
    let payload = ResultParams {
        task_id: "a".into(),
        attempt_id: 1,
        receipt: DelegatedReceipt {
            status: "Completed".into(),
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
        },
        output,
        patch: None,
        epoch: 1,
    };
    let entry = Entry::new(
        OutboxKey {
            target_env: "main".into(),
            task_id: "a".into(),
            attempt_id: "1".into(),
            op: OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&payload).unwrap(),
        0,
    );
    assert_eq!(s.stage_result(&entry, 1).unwrap(), EnqueueOutcome::Enqueued);
    assert_eq!(s.admit("b", 1, 1).unwrap(), DelegateAck::Accepted);
    assert_eq!(
        s.stage_result(&entry, 1).unwrap(),
        EnqueueOutcome::Duplicate
    );
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    let mut queue = Outbox::new(db::open(&path, &noko_clock::SystemClock).unwrap(), 1).unwrap();
    assert_eq!(queue.due("main", 0, 1).unwrap(), vec![entry.clone()]);
    let mut second = entry.clone();
    second.key.task_id = "b".into();
    let mut payload: ResultParams = serde_json::from_str(&second.payload_json).unwrap();
    payload.task_id = "b".into();
    payload.output.task_id = "b".into();
    second.payload_json = serde_json::to_string(&payload).unwrap();
    assert_eq!(
        s.stage_result(&second, 1).unwrap(),
        EnqueueOutcome::Enqueued
    );
    assert_eq!(
        s.admit("c", 1, 1).unwrap(),
        DelegateAck::Rejected(RejectReason::Overloaded)
    );
    drop(s);
    let mut s = store(&dir);
    assert_eq!(
        s.admit("c", 1, 1).unwrap(),
        DelegateAck::Rejected(RejectReason::Overloaded)
    );
    assert!(queue.ack(&entry.key).unwrap());
    assert_eq!(queue.promote_results("main").unwrap(), 1);
    assert_eq!(queue.due("main", 0, 1).unwrap(), vec![second.clone()]);
    assert_eq!(queue.promote_results("main").unwrap(), 0);
    assert!(queue.ack(&second.key).unwrap());
    assert!(!queue.ack(&second.key).unwrap());
    assert_eq!(queue.promote_results("main").unwrap(), 0);
    assert!(queue.due("main", 0, 1).unwrap().is_empty());
    assert_eq!(
        s.stage_result(&second, 1).unwrap(),
        EnqueueOutcome::Duplicate
    );
    assert_eq!(
        s.admit("c", 1, 1).unwrap(),
        DelegateAck::Rejected(RejectReason::Overloaded)
    );
    assert_eq!(s.admit("c", 2, 1).unwrap(), DelegateAck::Accepted);
}

mod delegate_sub_support;

#[tokio::test]
async fn supervisor_runs_script_and_persists_result() {
    use noko_mesh::{
        delegate_sub::{NoWorkspace, SubSupervisorContext, supervise_admitted},
        outbox::Outbox,
        rpc::ResultParams,
    };
    use noko_orchestrator::{
        caps::{
            Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
            WorkspaceSnapshot,
        },
        launcher::{LaunchOutcome, OutputPayload, testing::ScriptedLauncher},
        output_ref::OutputStore,
        receipt::DroneTerminalStatus,
    };
    let dir = tempfile::tempdir().unwrap();
    let s = store(&dir);
    let root = dir.path().canonicalize().unwrap().join("private");
    let outputs = OutputStore::open(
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
    let store = tokio::sync::Mutex::new(s);
    store.lock().await.admit(&task, 1, 1).unwrap();
    let path = root.join("result.txt");
    std::fs::write(&path, b"hello").unwrap();
    let launcher = ScriptedLauncher::default();
    launcher.scripts.lock().unwrap().push_back((
        vec![],
        Ok(LaunchOutcome {
            terminal: DroneTerminalStatus::Completed,
            exit_code: Some(0),
            steps_completed: 1,
            artifacts: vec![],
            output: OutputPayload {
                media_type: "text/plain".into(),
                path,
            },
        }),
    ));
    let outputs = tokio::sync::Mutex::new(outputs);
    let redactor = noko_redact::Redactor::new();
    let ctx = SubSupervisorContext {
        store: &store,
        outputs: &outputs,
        launcher: &launcher,
        workspace: &NoWorkspace,
        task: &task,
        target: "main",
        epoch: 1,
        wait_user_timeout_ms: 1000,
        outbox_capacity: 5,
        redactor: &redactor,
        progress: None,
    };
    supervise_admitted(&ctx, &plan, tokio_util::sync::CancellationToken::new())
        .await
        .unwrap();
    let queue = Outbox::with_defaults(
        db::open(&root.join("mesh.sqlite"), &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let entries = queue.due("main", i64::MAX, 1).unwrap();
    let result: ResultParams = serde_json::from_str(&entries[0].payload_json).unwrap();
    assert_eq!(result.receipt.status, "Completed");
    assert_eq!(result.output.byte_len, 5);
}

struct BlockingLauncher;
impl noko_orchestrator::launcher::DroneLauncher for BlockingLauncher {
    fn launch<'a>(
        &'a self,
        _plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        sink: noko_orchestrator::launcher::DroneEventSink,
        cancel: tokio_util::sync::CancellationToken,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<
            noko_orchestrator::launcher::LaunchOutcome,
            noko_orchestrator::launcher::LaunchError,
        >,
    > {
        Box::pin(async move {
            sink.send(noko_orchestrator::launcher::DroneSignal::Escalation {
                request_id: "r".parse().unwrap(),
                kind: noko_orchestrator::state::EscalationKind::HardTimeout,
            })
            .await
            .unwrap();
            cancel.cancelled().await;
            Err(noko_orchestrator::launcher::LaunchError("stopped".into()))
        })
    }
    fn answer<'a>(
        &'a self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
        _request: noko_orchestrator::ids::EscalationRequestId,
        _answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<(), noko_orchestrator::launcher::LaunchError>,
    > {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn wait_user_timeout_fails_attempt() {
    use noko_mesh::{
        delegate_sub::{NoWorkspace, SubSupervisorContext, supervise_admitted},
        outbox::{Outbox, OutboxOp},
        rpc::ResultParams,
    };
    use noko_orchestrator::{
        caps::{
            Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
            WorkspaceSnapshot,
        },
        output_ref::OutputStore,
    };
    let dir = tempfile::tempdir().unwrap();
    let s = store(&dir);
    let root = dir.path().canonicalize().unwrap().join("private");
    let outputs = OutputStore::open(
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
    let store = tokio::sync::Mutex::new(s);
    store.lock().await.admit(&task, 1, 1).unwrap();
    let outputs = tokio::sync::Mutex::new(outputs);
    let redactor = noko_redact::Redactor::new();
    let ctx = SubSupervisorContext {
        store: &store,
        outputs: &outputs,
        launcher: &BlockingLauncher,
        workspace: &NoWorkspace,
        task: &task,
        target: "main",
        epoch: 1,
        wait_user_timeout_ms: 0,
        outbox_capacity: 5,
        redactor: &redactor,
        progress: None,
    };
    tokio::time::timeout(
        std::time::Duration::from_secs(2),
        supervise_admitted(&ctx, &plan, tokio_util::sync::CancellationToken::new()),
    )
    .await
    .unwrap()
    .unwrap();
    let queue = Outbox::with_defaults(
        db::open(&root.join("mesh.sqlite"), &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let entries = queue.due("main", i64::MAX, 5).unwrap();
    let result = entries
        .iter()
        .find(|e| e.key.op == OutboxOp::DroneResult)
        .unwrap();
    let params: ResultParams = serde_json::from_str(&result.payload_json).unwrap();
    assert_eq!(params.receipt.status, "WaitUserTimeout");
}

struct ClosedSignalLauncher;
impl noko_orchestrator::launcher::DroneLauncher for ClosedSignalLauncher {
    fn launch<'a>(
        &'a self,
        _plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
        sink: noko_orchestrator::launcher::DroneEventSink,
        cancel: tokio_util::sync::CancellationToken,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<
            noko_orchestrator::launcher::LaunchOutcome,
            noko_orchestrator::launcher::LaunchError,
        >,
    > {
        Box::pin(async move {
            drop(sink);
            cancel.cancelled().await;
            Err(noko_orchestrator::launcher::LaunchError("stopped".into()))
        })
    }
    fn answer<'a>(
        &'a self,
        _drone: noko_orchestrator::ids::DroneId,
        _attempt: noko_orchestrator::ids::AttemptId,
        _request: noko_orchestrator::ids::EscalationRequestId,
        _answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<(), noko_orchestrator::launcher::LaunchError>,
    > {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn supervisor_handles_closed_signal_channel_before_teardown() {
    use noko_mesh::{
        delegate_sub::{NoWorkspace, SubSupervisorContext, supervise_admitted},
        outbox::{Outbox, OutboxOp},
        rpc::ResultParams,
    };
    use noko_orchestrator::{
        caps::{
            Executor, LaunchDigest, ResolvedLaunchPlan, WorkflowCaps, WorkflowOrigin,
            WorkspaceSnapshot,
        },
        output_ref::OutputStore,
    };
    let dir = tempfile::tempdir().unwrap();
    let s = store(&dir);
    let root = dir.path().canonicalize().unwrap().join("private");
    let outputs = OutputStore::open(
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
    let store = tokio::sync::Mutex::new(s);
    store.lock().await.admit(&task, 1, 1).unwrap();
    let outputs = tokio::sync::Mutex::new(outputs);
    let redactor = noko_redact::Redactor::new();
    let ctx = SubSupervisorContext {
        store: &store,
        outputs: &outputs,
        launcher: &ClosedSignalLauncher,
        workspace: &NoWorkspace,
        task: &task,
        target: "main",
        epoch: 1,
        wait_user_timeout_ms: 1000,
        outbox_capacity: 5,
        redactor: &redactor,
        progress: None,
    };
    let cancellation = tokio_util::sync::CancellationToken::new();
    let trigger = cancellation.clone();
    let run = supervise_admitted(&ctx, &plan, cancellation);
    let cancel = async {
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        trigger.cancel();
    };
    let (result, ()) = tokio::time::timeout(std::time::Duration::from_secs(2), async {
        tokio::join!(run, cancel)
    })
    .await
    .unwrap();
    result.unwrap();
    let queue = Outbox::with_defaults(
        db::open(&root.join("mesh.sqlite"), &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let entries = queue.due("main", i64::MAX, 5).unwrap();
    let result = entries
        .iter()
        .find(|e| e.key.op == OutboxOp::DroneResult)
        .unwrap();
    let params: ResultParams = serde_json::from_str(&result.payload_json).unwrap();
    assert_eq!(params.receipt.status, "Cancelled");
}

struct LoopbackHandler;
impl noko_mesh::transport::InboundHandler for LoopbackHandler {
    fn handle(
        &self,
        _ctx: noko_mesh::transport::InboundCtx,
    ) -> noko_mesh::identity::BoxFuture<'_, Result<serde_json::Value, noko_mesh::rpc::RpcError>>
    {
        Box::pin(async { Ok(json!({})) })
    }
}

#[tokio::test]
async fn sub_cannot_send_authority_methods() {
    use noko_mesh::{
        framing::MeshLimits,
        handshake::{HandshakeStore, start_node_epoch},
        identity::{ListenPolicy, StaticPeerResolver},
        rpc::{HelloParams, NodeRole, WireMethod},
        transport::MeshConnection,
    };
    use std::{collections::BTreeMap, sync::Arc, time::Duration};
    let temp_root = std::env::temp_dir().canonicalize().unwrap();
    let main_dir = tempfile::tempdir_in(&temp_root).unwrap();
    let sub_dir = tempfile::tempdir_in(&temp_root).unwrap();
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
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let main_resolver = StaticPeerResolver(BTreeMap::from([(addr.ip(), sub_peer)]));
    let sub_resolver = StaticPeerResolver(BTreeMap::from([(addr.ip(), main_peer)]));
    let (main, sub) = tokio::join!(
        MeshConnection::dial(addr, &main_resolver, main_store, MeshLimits::default()),
        MeshConnection::accept(
            &listener,
            ListenPolicy::Loopback,
            &sub_resolver,
            sub_store,
            MeshLimits::default()
        )
    );
    let (main, sub) = (main.unwrap(), sub.unwrap());
    let sub_listener = sub.clone();
    let sub_task =
        tokio::spawn(async move { sub_listener.serve_inbound(Arc::new(LoopbackHandler)).await });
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
    let main_listener = main.clone();
    let main_task =
        tokio::spawn(async move { main_listener.serve_inbound(Arc::new(LoopbackHandler)).await });
    for method in [
        WireMethod::DroneDelegate,
        WireMethod::DroneAnswer,
        WireMethod::DroneCancel,
    ] {
        let mut stream = sub
            .open_stream(noko_mesh::rpc::method_stream_class(method))
            .await
            .unwrap();
        let task = format!("sub/{}", uuid::Uuid::now_v7());
        let request = json!({"jsonrpc":"2.0", "id":1, "method":method.as_str(), "params":{"epoch":sub_guard.epoch, "task_id":task}});
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        noko_mesh::framing::write_frame(
            &mut stream,
            &serde_json::to_vec(&request).unwrap(),
            deadline,
        )
        .await
        .unwrap();
        let bytes = noko_mesh::framing::read_frame(&mut stream, &MeshLimits::default(), deadline)
            .await
            .unwrap();
        let response: noko_mesh::rpc::Response = serde_json::from_slice(&bytes).unwrap();
        match response.body {
            noko_mesh::rpc::ResponseBody::Error { error } => assert_eq!(
                error.code,
                noko_mesh::rpc::ErrorCode::RoleForbidden.as_i64(),
                "{method:?}"
            ),
            other => panic!("expected RoleForbidden, received {other:?}"),
        }
        let db = noko_mesh::db::open(
            &main_dir.path().join("mesh/mesh.sqlite"),
            &noko_clock::SystemClock,
        )
        .unwrap();
        let tasks = noko_mesh::delegate_sub::SubTaskStore::new(db).unwrap();
        assert!(tasks.existing(&task).unwrap().is_none());
    }
    main_task.abort();
    sub_task.abort();
    let _ = main_task.await;
    let _ = sub_task.await;
}

#[tokio::test]
async fn cross_origin_task_id_rejected() {
    let peer = delegate_sub_support::EndpointFixture::new().await;
    let mut request = peer.params();
    request.task_id = format!("other/{}", uuid::Uuid::now_v7());
    let task = request.task_id.clone();
    assert!(
        peer.delegate(request)
            .await
            .unwrap_err()
            .to_string()
            .contains("ingress rejected")
    );
    assert!(peer.store.lock().await.existing(&task).unwrap().is_none());
}

#[tokio::test]
async fn endpoint_epoch_mismatch_rejected_without_admission() {
    let peer = delegate_sub_support::EndpointFixture::new().await;
    let mut request = peer.params();
    request.epoch += 1;
    let task = request.task_id.clone();
    assert!(peer.delegate(request).await.is_err());
    assert!(peer.store.lock().await.existing(&task).unwrap().is_none());
}

#[tokio::test]
async fn hop_count_nonzero_rejected() {
    let peer = delegate_sub_support::EndpointFixture::new().await;
    let mut request = peer.params();
    request.hop_count = 1;
    assert!(peer.delegate(request).await.is_err());
}

#[tokio::test]
async fn missing_capability_rejected() {
    let peer = delegate_sub_support::EndpointFixture::new().await;
    let mut request = peer.params();
    request.required_capabilities.push("plugin:missing".into());
    assert_eq!(
        serde_json::from_value::<DelegateAck>(peer.delegate(request).await.unwrap()).unwrap(),
        DelegateAck::Rejected(RejectReason::MissingCapability)
    );
}

#[tokio::test]
async fn bundle_not_staged_rejected() {
    let peer = delegate_sub_support::EndpointFixture::new().await;
    assert_eq!(
        serde_json::from_value::<DelegateAck>(peer.delegate(peer.params()).await.unwrap()).unwrap(),
        DelegateAck::Rejected(RejectReason::BundleNotStaged)
    );
}

#[tokio::test]
async fn replay_terminal_returns_terminal() {
    delegate_sub_support::replay_terminal_returns_terminal().await;
}

#[tokio::test]
async fn answer_resolves_once_conflict_on_different() {
    delegate_sub_support::answer_resolves_once_conflict_on_different().await;
}

#[tokio::test]
async fn answer_stale_attempt_rejected() {
    delegate_sub_support::answer_stale_attempt_rejected().await;
}

#[tokio::test]
async fn cancel_queued_immediate_ack() {
    delegate_sub_support::cancel_queued_immediate_ack().await;
}

#[tokio::test]
async fn cancel_unknown_task() {
    delegate_sub_support::cancel_unknown_task().await;
}

#[tokio::test]
async fn delegate_accepted_persisted_before_reply() {
    delegate_sub_support::delegate_accepted_persisted_before_reply().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn duplicate_delegate_in_flight_no_second_execution() {
    delegate_sub_support::duplicate_delegate_in_flight_no_second_execution().await;
}

#[tokio::test]
async fn overloaded_rejected() {
    delegate_sub_support::overloaded_rejected().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn admission_never_exceeds_slots_concurrent() {
    delegate_sub_support::admission_never_exceeds_slots_concurrent().await;
}

struct MissingBaseWorkspace;
impl noko_mesh::delegate_sub::WorkspaceImporter for MissingBaseWorkspace {
    fn prepare<'a>(
        &'a self,
        _: &'a str,
        _: u64,
        _: &'a noko_mesh::rpc::WorkspaceSpec,
        _: &'a [noko_mesh::framing::ArtifactHeader],
    ) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<std::path::PathBuf>> {
        Box::pin(async {
            Err(std::io::Error::new(
                std::io::ErrorKind::NotFound,
                noko_mesh::sync::MissingBaseCommit,
            ))
        })
    }
    fn result_patch<'a>(
        &'a self,
        _: &'a str,
        _: u64,
        _: &'a std::path::Path,
    ) -> noko_mesh::identity::BoxFuture<
        'a,
        std::io::Result<Option<noko_mesh::framing::ArtifactHeader>>,
    > {
        Box::pin(async { Ok(None) })
    }
}

#[tokio::test]
async fn preparation_failure_is_terminal_and_queryable_over_loopback() {
    let peer = delegate_sub_support::EndpointFixture::with_workspace(
        None,
        std::sync::Arc::new(MissingBaseWorkspace),
    )
    .await;
    let mut request = peer.params();
    peer.seed_staged_bundle(&mut request);
    let task = request.task_id.clone();
    let result: DelegateAck =
        serde_json::from_value(peer.delegate(request).await.unwrap()).unwrap();
    assert_eq!(result, DelegateAck::Accepted);
    let query = noko_mesh::rpc::QueryAttemptParams {
        task_id: task.clone(),
        attempt_id: 1,
        epoch: peer.epoch,
    };
    for _ in 0..2 {
        let response = peer
            .main
            .request(
                noko_mesh::rpc::WireMethod::DroneQueryAttempt,
                serde_json::to_value(&query).unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            serde_json::from_value::<noko_mesh::rpc::QueryAttemptResult>(response).unwrap(),
            noko_mesh::rpc::QueryAttemptResult::Accepted
        );
    }
    assert_eq!(
        peer.store.lock().await.existing(&task).unwrap(),
        Some(DelegateAck::ReplayTerminal {
            status: "FailedError".into()
        })
    );
    let entries = peer.outbox.lock().await.due("main", i64::MAX, 10).unwrap();
    let result: noko_mesh::rpc::ResultParams =
        serde_json::from_str(&entries[0].payload_json).unwrap();
    assert_eq!(result.receipt.status, "FailedError");
    assert_eq!(result.output.byte_len, "prepare_failed".len() as u64);
}

#[tokio::test]
async fn overload_rejected_before_workspace_preparation() {
    let peer = delegate_sub_support::EndpointFixture::with_workspace(
        None,
        std::sync::Arc::new(MissingBaseWorkspace),
    )
    .await;
    assert_eq!(
        peer.store.lock().await.admit("occupied", 1, 1).unwrap(),
        DelegateAck::Accepted
    );
    let mut request = peer.params();
    peer.seed_staged_bundle(&mut request);
    let result: DelegateAck =
        serde_json::from_value(peer.delegate(request).await.unwrap()).unwrap();
    assert_eq!(result, DelegateAck::Rejected(RejectReason::Overloaded));
}
