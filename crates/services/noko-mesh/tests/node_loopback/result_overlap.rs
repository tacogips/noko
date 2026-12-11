use super::*;
use std::future::Future;

struct OverlapExporter {
    root: std::path::PathBuf,
    calls: AtomicUsize,
    entered: tokio::sync::Notify,
    resume: tokio::sync::Notify,
}
impl noko_mesh::delegate_main::WorkspaceExporter for OverlapExporter {
    fn export<'a>(
        &'a self,
        _: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
    ) -> BoxFuture<'a, std::io::Result<noko_mesh::delegate_main::WorkspaceArtifacts>> {
        Box::pin(async { Err(std::io::Error::other("unused")) })
    }
    fn stage_result(&self, bytes: &[u8]) -> std::io::Result<std::path::PathBuf> {
        let path = self.root.join(format!("patch-{}", uuid::Uuid::now_v7()));
        std::fs::write(&path, bytes)?;
        Ok(path)
    }
    fn import_result<'a>(
        &'a self,
        _: &'a str,
        _: &'a std::path::Path,
    ) -> BoxFuture<'a, std::io::Result<()>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.entered.notify_one();
            self.resume.notified().await;
            Ok(())
        })
    }
}

#[tokio::test]
async fn overlapping_same_attempt_results_are_fenced() {
    use noko_mesh::{
        delegate_main::{MainDelegator, MainFenceEvent, MainFenceStore},
        framing::{ArtifactHeader, ArtifactPurpose, StreamClass},
        ingress::ConnPhase,
        node::{MainDelegateAdapter, artifact_staging},
        rpc::{DelegatedReceipt, ResultAck, ResultParams},
    };
    use noko_orchestrator::{
        caps::{LaunchDigest, WorkflowOrigin},
        output_ref::OutputStore,
        state::{DroneRecord, DroneState, DroneStore, Placement},
    };
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let handshake = HandshakeStore::open(&root, NodeRole::Main, "main").unwrap();
    handshake
        .enroll_peer("sub", &"sub-peer".parse().unwrap(), NodeRole::Sub)
        .unwrap();
    let mesh_path = root.join("mesh/mesh.sqlite");
    let mesh_db = noko_mesh::db::open(&mesh_path, &noko_clock::SystemClock).unwrap();
    mesh_db
        .connection()
        .execute(
            "UPDATE peer_bindings SET active_bot='bot', known_epoch=1 WHERE env_id='sub'",
            [],
        )
        .unwrap();
    let drone = uuid::Uuid::now_v7().try_into().unwrap();
    let task = format!("main/{drone}");
    let mut fences = MainFenceStore::new(mesh_db).unwrap();
    fences
        .transition(&task, MainFenceEvent::DispatchTo("sub".into()))
        .unwrap();
    let scheduler =
        noko_mesh::scheduler::MeshScheduler::new(rusqlite::Connection::open_in_memory().unwrap())
            .unwrap();
    let exporter = Arc::new(OverlapExporter {
        root: dir.path().into(),
        calls: AtomicUsize::new(0),
        entered: tokio::sync::Notify::new(),
        resume: tokio::sync::Notify::new(),
    });
    let delegator = MainDelegator::new(
        "main".parse().unwrap(),
        fences,
        Arc::new(scheduler),
        exporter.clone(),
    );
    let output_db = root.join("orchestrator.sqlite");
    let drones = DroneStore::new(
        noko_orchestrator::db::open(&output_db, &noko_clock::SystemClock).unwrap(),
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    drones
        .create(&DroneRecord {
            id: drone,
            topic: "topic:test".parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            state: DroneState::Running,
            placement: Placement::Remote {
                env_id: "sub".into(),
            },
            origin: WorkflowOrigin::Registered,
            launch_digest: LaunchDigest("0".repeat(64)),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: String::new(),
            updated_at: String::new(),
        })
        .unwrap();
    let outputs = OutputStore::open(
        &root,
        noko_orchestrator::db::open(&output_db, &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let (signals, mut receiver) = tokio::sync::mpsc::unbounded_channel();
    let adapter = MainDelegateAdapter {
        delegator: Arc::new(delegator),
        builder: Arc::new(UnusedResultBuilder),
        handshake,
        drones: std::sync::Mutex::new(drones),
        epoch: 1,
        signals,
        outputs: tokio::sync::Mutex::new(outputs),
        result_artifacts: Arc::new(std::sync::Mutex::new(Default::default())),
    };
    let make_header = |purpose, bytes: &[u8]| ArtifactHeader {
        purpose,
        task_id: task.clone(),
        attempt_id: 1,
        sha256: ring::digest::digest(&ring::digest::SHA256, bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
        byte_len: bytes.len() as u64,
        media_type: "text/plain".into(),
    };
    let output = make_header(ArtifactPurpose::Output, b"abc");
    let patch = make_header(ArtifactPurpose::Patch, b"patch");
    for (kind, header, bytes) in [(0, &output, &b"abc"[..]), (1, &patch, &b"patch"[..])] {
        artifact_staging::receive(
            &adapter.result_artifacts,
            ("sub".into(), 1, task.clone(), 1, kind),
            header.clone(),
            bytes,
        )
        .await
        .unwrap();
    }
    let params = ResultParams {
        task_id: task,
        attempt_id: 1,
        receipt: DelegatedReceipt {
            status: "Completed".into(),
            exit_code: Some(0),
            steps_completed: 1,
            artifact_count: 0,
        },
        output,
        patch: Some(patch),
        epoch: 1,
    };
    let request = || InboundCtx {
        connection_id: uuid::Uuid::now_v7(),
        session: ConnPhase::Ready {
            version: 2,
            peer_env: "sub".into(),
            peer_bot: "bot".into(),
            peer_epoch: 1,
        },
        class: StreamClass::Task,
        method: WireMethod::DroneResult,
        params: serde_json::to_value(&params).unwrap(),
        artifact: None,
    };
    let first = adapter.handle(request());
    tokio::pin!(first);
    tokio::select! {
        _ = exporter.entered.notified() => {},
        result = &mut first => panic!("first call completed early: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(10)) => panic!("first import did not start"),
    }
    let second = adapter.handle(request());
    tokio::pin!(second);
    assert!(
        std::future::poll_fn(|cx| std::task::Poll::Ready(second.as_mut().poll(cx).is_pending()))
            .await
    );
    exporter.resume.notify_one();
    let (first, second) = tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(first, second)
    })
    .await
    .unwrap();
    assert_eq!(
        serde_json::from_value::<ResultAck>(first.unwrap()).unwrap(),
        ResultAck::Committed
    );
    assert_eq!(
        serde_json::from_value::<ResultAck>(second.unwrap()).unwrap(),
        ResultAck::Duplicate
    );
    assert_eq!(exporter.calls.load(Ordering::SeqCst), 1);
    assert!(matches!(
        receiver.recv().await.unwrap().2,
        noko_orchestrator::launcher::DroneSignal::Event(
            noko_orchestrator::state::DroneEvent::CompleteOk
        )
    ));
    assert!(receiver.try_recv().is_err());
    let mut staging = adapter.result_artifacts.lock().unwrap();
    assert!(staging.is_empty());
    staging.set_max_artifact_bytes(0).unwrap();
}
