struct RecordingWorkspace {
    calls: std::sync::atomic::AtomicUsize,
    fail: bool,
}

struct AlreadyTerminalTransport;

impl noko_mesh::delegate_main::MainOutboxTransport for AlreadyTerminalTransport {
    fn cancel<'a>(&'a self, _: &'a noko_mesh::outbox::Entry) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::CancelResult>> {
        Box::pin(async { Ok(noko_mesh::rpc::CancelResult::AlreadyTerminal) })
    }
    fn answer<'a>(&'a self, _: &'a noko_mesh::outbox::Entry) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::rpc::AnswerResult>> {
        Box::pin(async { Err(std::io::Error::other("unexpected answer")) })
    }
}

#[tokio::test]
async fn already_terminal_cancel_preserves_fence_for_buffered_result() {
    use noko_orchestrator::launcher::RemoteDroneExecutor;
    let ResultFixture { dir, main, plan, mut outputs, receipt, header, ingress, phase, binding } = result_fixture().await;
    main.cancel_remote(plan.drone_id, plan.attempt).await.unwrap();
    let path = dir.path().canonicalize().unwrap().join("private/mesh.sqlite");
    let mut outbox = noko_mesh::outbox::Outbox::with_defaults(db::open(&path, &noko_clock::SystemClock).unwrap()).unwrap();
    assert_eq!(noko_mesh::delegate_main::flush_main_outbox(&mut outbox, &mut store(&dir), &AlreadyTerminalTransport, "peer", 0, 10).await.unwrap(), 1);
    assert!(outbox.due("peer", 0, 10).unwrap().is_empty());
    assert_eq!(store(&dir).get(&header.task_id).unwrap().phase, MainFencePhase::Cancelling("peer".into(), 1));
    let session = noko_mesh::delegate_main::InboundSession { ingress: &ingress, phase: &phase, binding: &binding };
    assert_eq!(main.commit_result(&session, 1, None, &header, b"abc", &plan.topic, receipt, &mut outputs).await.unwrap(), noko_mesh::rpc::ResultAck::Committed);
    assert_eq!(store(&dir).get(&header.task_id).unwrap().phase, MainFencePhase::Terminal("peer".into(), 1));
}

impl noko_mesh::delegate_main::WorkspaceExporter for RecordingWorkspace {
    fn export<'a>(&'a self, plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<noko_mesh::delegate_main::WorkspaceArtifacts>> {
        noko_mesh::delegate_main::WorkspaceExporter::export(&noko_mesh::delegate_main::NoWorkspace, plan)
    }
    fn import_result<'a>(&'a self, _task: &'a str, _patch: &'a std::path::Path) -> noko_mesh::identity::BoxFuture<'a, std::io::Result<()>> {
        Box::pin(async move {
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if self.fail { Err(std::io::Error::other("import failed")) } else { Ok(()) }
        })
    }
}

#[tokio::test]
async fn result_rejects_another_authenticated_peer() {
    let ResultFixture { dir, main, plan, mut outputs, receipt, header, ingress, .. } = result_fixture().await;
    let phase = noko_mesh::ingress::ConnPhase::Ready { version: 2, peer_env: "other".into(), peer_bot: "bot".into(), peer_epoch: 1 };
    let binding = noko_mesh::ingress::PeerBinding { env_id: "other".into(), active_bot: Some("bot".into()), known_epoch: 1 };
    let session = noko_mesh::delegate_main::InboundSession { ingress: &ingress, phase: &phase, binding: &binding };
    assert!(main.commit_result(&session, 1, None, &header, b"abc", &plan.topic, receipt, &mut outputs).await.is_err());
    assert_eq!(store(&dir).get(&header.task_id).unwrap().phase, MainFencePhase::PendingAck("peer".into(), 1));
}

#[tokio::test]
async fn result_patch_import_once_and_failure_preserves_fence() {
    for fail in [false, true] {
        let workspace = std::sync::Arc::new(RecordingWorkspace { calls: std::sync::atomic::AtomicUsize::new(0), fail });
        let ResultFixture { dir, main, plan, mut outputs, receipt, header, ingress, phase, binding } = result_fixture_with_workspace(workspace.clone()).await;
        let session = noko_mesh::delegate_main::InboundSession { ingress: &ingress, phase: &phase, binding: &binding };
        let patch = std::path::Path::new("verified.patch");
        let result = main.commit_result(&session, 1, Some(patch), &header, b"abc", &plan.topic, receipt.clone(), &mut outputs).await;
        if fail {
            assert!(result.is_err());
            assert_eq!(store(&dir).get(&header.task_id).unwrap().phase, MainFencePhase::PendingAck("peer".into(), 1));
            assert!(outputs.issue_receipt(plan.drone_id, plan.attempt).unwrap().is_none());
        } else {
            assert_eq!(result.unwrap(), noko_mesh::rpc::ResultAck::Committed);
            assert_eq!(main.commit_result(&session, 1, Some(patch), &header, b"abc", &plan.topic, receipt, &mut outputs).await.unwrap(), noko_mesh::rpc::ResultAck::Duplicate);
        }
        assert_eq!(workspace.calls.load(std::sync::atomic::Ordering::SeqCst), 1);
    }
}
