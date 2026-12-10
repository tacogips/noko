use super::*;
use noko_orchestrator::{
    coalesce::{Alert, AlertKind},
    launcher::LaunchError,
};

#[tokio::test(start_paused = true)]
async fn local_launch_error_drains_pending_alerts_without_blocking() {
    let mut f = fixture();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (sender, _receiver) = mpsc::channel(1);
    let p = plan();
    sender
        .try_send(Alert {
            drone_id: p.drone_id,
            kind: AlertKind::QuestionRequested,
        })
        .unwrap();
    f.supervisor = DroneSupervisor::new(store, outputs, f.launcher.clone(), None, sender, clock);
    let request = "question-error".parse().unwrap();
    f.launcher.scripts.lock().unwrap().push_back((
        vec![
            progress_event(),
            DroneSignal::Escalation {
                request_id: request,
                kind: EscalationKind::Question {
                    prompt: "Continue?".into(),
                    options: vec![],
                },
            },
        ],
        Err(LaunchError("injected".into())),
    ));
    f.supervisor
        .spawn(p.clone(), Executor::Local)
        .await
        .unwrap();
    let result = tokio::time::timeout(Duration::from_secs(1), f.supervisor.join_next())
        .await
        .unwrap()
        .unwrap();
    assert!(result.is_err());
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    assert_eq!(
        f.store
            .get_escalation(p.drone_id, p.attempt, &"question-error".parse().unwrap())
            .unwrap()
            .unwrap()
            .status,
        EscalationStatus::Pending
    );
}

#[tokio::test(start_paused = true)]
async fn hard_timeout_while_cancelling_drops_uncooperative_launcher() {
    let mut f = uncooperative_fixture(vec![progress_event()]);
    f.supervisor.set_teardown_grace(Duration::from_secs(2));
    let p = plan();
    f.supervisor
        .spawn_with_timeout(p.clone(), Executor::Local, Duration::from_secs(10))
        .await
        .unwrap();
    tokio::task::yield_now().await;
    f.supervisor.cancel(p.drone_id).await.unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Cancelling
    );
    tokio::time::advance(Duration::from_secs(10)).await;
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(2)).await;
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    assert_eq!(f.alerts.recv().await.unwrap().kind, AlertKind::HardTimeout);
}

#[tokio::test]
async fn recovery_persists_host_restart_reason() {
    let mut f = fixture();
    let p = plan();
    f.store
        .create(&DroneRecord {
            id: p.drone_id,
            topic: p.topic.clone(),
            attempt: p.attempt,
            state: DroneState::Running,
            placement: Placement::Local,
            origin: p.origin,
            launch_digest: p.digest.clone(),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: "now".into(),
            updated_at: "now".into(),
        })
        .unwrap();
    f.supervisor.recover_on_start().await.unwrap();
    let path = f
        ._dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/service.sqlite");
    let db = db::open(&path, &noko_clock::SystemClock).unwrap();
    let reason: String = db
        .connection()
        .query_row(
            "SELECT failure_reason FROM drone_events WHERE drone = ?1",
            [p.drone_id.to_string()],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(reason, "HostRestart");
}

#[tokio::test(start_paused = true)]
async fn reattached_remote_uses_persisted_expired_deadline() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn_with_timeout(
            p.clone(),
            Executor::Remote("node".into()),
            Duration::from_secs(3600),
        )
        .await
        .unwrap();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    store.save_launch_plan(&p, 0).unwrap();
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (sender, alerts) = mpsc::channel(8);
    f.supervisor = DroneSupervisor::new(
        store,
        outputs,
        f.launcher.clone(),
        Some(Arc::new(Remote)),
        sender,
        clock,
    );
    f.alerts = alerts;
    f.supervisor.recover_on_start().await.unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    assert_eq!(f.alerts.recv().await.unwrap().kind, AlertKind::HardTimeout);
}

#[tokio::test]
async fn recovery_relaunches_unstarted_attempt_from_persisted_plan() {
    let mut f = fixture();
    let p = plan();
    let record = DroneRecord {
        id: p.drone_id,
        topic: p.topic.clone(),
        attempt: p.attempt,
        state: DroneState::Queued,
        placement: Placement::Local,
        origin: p.origin,
        launch_digest: p.digest.clone(),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: "now".into(),
        updated_at: "now".into(),
    };
    f.store.create_with_plan(&record, &p, i64::MAX).unwrap();
    script(&f, vec![progress_event()]);
    f.supervisor.recover_on_start().await.unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(f.launcher.plans.lock().unwrap()[0].attempt, p.attempt);
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Completed
    );
}

struct UncertainRemote(noko_orchestrator::launcher::DelegateOutcome);
impl noko_orchestrator::launcher::RemoteDroneExecutor for UncertainRemote {
    fn delegate<'a>(
        &'a self,
        _: &'a ResolvedLaunchPlan,
        _: &'a str,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<noko_orchestrator::launcher::RemoteAck, noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async {
            Err(noko_orchestrator::launcher::RemoteError(
                "lost acknowledgement".into(),
            ))
        })
    }
    fn query_attempt(
        &self,
        _: noko_orchestrator::ids::DroneId,
        _: noko_orchestrator::ids::AttemptId,
    ) -> noko_orchestrator::launcher::BoxFuture<'_, noko_orchestrator::launcher::DelegateOutcome>
    {
        Box::pin(async move { self.0 })
    }
    fn cancel_remote(
        &self,
        _: noko_orchestrator::ids::DroneId,
        _: noko_orchestrator::ids::AttemptId,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async { Ok(()) })
    }
    fn deliver_answer(
        &self,
        _: noko_orchestrator::ids::DroneId,
        _: noko_orchestrator::ids::AttemptId,
        _: noko_orchestrator::ids::EscalationRequestId,
        _: EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async { Ok(()) })
    }
}

async fn uncertain_fixture(outcome: noko_orchestrator::launcher::DelegateOutcome) -> Fixture {
    let mut f = fixture();
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (sender, alerts) = mpsc::channel(8);
    f.supervisor = DroneSupervisor::new(
        store,
        outputs,
        f.launcher.clone(),
        Some(Arc::new(UncertainRemote(outcome))),
        sender,
        clock,
    );
    f.alerts = alerts;
    f
}

#[tokio::test(start_paused = true)]
async fn uncertain_then_accepted_stays_active() {
    use noko_orchestrator::launcher::DelegateOutcome;
    let mut f = uncertain_fixture(DelegateOutcome::Accepted).await;
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    tokio::task::yield_now().await;
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Starting
    );
    f.supervisor
        .ingest_remote_signal(p.drone_id, p.attempt, progress_event())
        .await
        .unwrap();
    f.supervisor
        .ingest_remote_signal(
            p.drone_id,
            p.attempt,
            DroneSignal::Event(DroneEvent::CompleteOk),
        )
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Completed
    );
}

#[tokio::test(start_paused = true)]
async fn uncertain_then_rejected_fails_definitively() {
    use noko_orchestrator::launcher::DelegateOutcome;
    let mut f = uncertain_fixture(DelegateOutcome::Rejected).await;
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    assert!(matches!(
        f.supervisor.join_next().await.unwrap(),
        Err(noko_orchestrator::monitor::MonitorError::RemoteRejected)
    ));
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
}

#[tokio::test(start_paused = true)]
async fn unresolved_remote_records_node_lost_and_blocks_retry() {
    use noko_orchestrator::launcher::DelegateOutcome;
    let mut f = uncertain_fixture(DelegateOutcome::Uncertain).await;
    f.supervisor.set_teardown_grace(Duration::from_secs(2));
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    f.supervisor.join_next().await.unwrap().unwrap();
    assert!(f.store.node_lost(p.drone_id, p.attempt).unwrap());
    assert!(matches!(
        f.supervisor.retry(p, Duration::from_secs(30)).await,
        Err(noko_orchestrator::monitor::MonitorError::RemoteUncertain)
    ));
}

#[tokio::test(start_paused = true)]
async fn remote_delegation_failure_awaits_ack_then_records_node_loss() {
    use noko_orchestrator::launcher::DelegateOutcome;
    let mut f = uncertain_fixture(DelegateOutcome::Uncertain).await;
    f.supervisor.set_teardown_grace(Duration::from_secs(2));
    let p = plan();
    f.supervisor
        .spawn(p.clone(), Executor::Remote("node".into()))
        .await
        .unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Starting
    );
    f.supervisor.join_next().await.unwrap().unwrap();
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::FailedError
    );
    assert!(f.store.node_lost(p.drone_id, p.attempt).unwrap());
}

#[tokio::test]
async fn retry_plan_write_failure_rolls_back_attempt_and_stale_plan_is_not_relaunched() {
    let mut f = fixture();
    let mut p = plan();
    let record = DroneRecord {
        id: p.drone_id,
        topic: p.topic.clone(),
        attempt: p.attempt,
        state: DroneState::FailedError,
        placement: Placement::Local,
        origin: p.origin,
        launch_digest: p.digest.clone(),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: "now".into(),
        updated_at: "now".into(),
    };
    f.store.create_with_plan(&record, &p, i64::MAX).unwrap();
    let path = f
        ._dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/service.sqlite");
    let db = db::open(&path, &noko_clock::SystemClock).unwrap();
    db.connection().execute_batch("CREATE TRIGGER fail_plan BEFORE INSERT ON drone_launch_plans BEGIN SELECT RAISE(ABORT, 'injected crash'); END;").unwrap();
    assert!(f.store.new_attempt_with_plan(&mut p, i64::MAX).is_err());
    assert_eq!(f.store.get(p.drone_id).unwrap().unwrap(), record);
    assert_eq!(
        f.store.launch_plan(p.drone_id).unwrap().unwrap().0.attempt,
        record.attempt
    );
    db.connection()
        .execute_batch("DROP TRIGGER fail_plan")
        .unwrap();
    // Simulate a legacy interrupted retry that persisted only the new attempt.
    let next = f
        .store
        .new_attempt(
            p.drone_id,
            noko_orchestrator::state::RetryAuthorization::Authorized,
        )
        .unwrap();
    f.supervisor.recover_on_start().await.unwrap();
    assert!(f.launcher.plans.lock().unwrap().is_empty());
    let recovered = f.store.get(p.drone_id).unwrap().unwrap();
    assert_eq!(recovered.attempt, next.attempt);
    assert_eq!(recovered.state, DroneState::FailedError);
    let reason: String = db
        .connection()
        .query_row(
            "SELECT failure_reason FROM drone_events WHERE drone=?1 ORDER BY id DESC LIMIT 1",
            [p.drone_id.to_string()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(reason, "HostRestart");
}

#[tokio::test(start_paused = true)]
async fn accepted_remote_starting_remains_active_after_recovery() {
    let mut f = remote_fixture();
    let p = plan();
    f.supervisor
        .spawn_with_timeout(
            p.clone(),
            Executor::Remote("node".into()),
            Duration::from_secs(3600),
        )
        .await
        .unwrap();
    assert!(f.store.delegation_accepted(p.drone_id, p.attempt).unwrap());
    let root = f._dir.path().canonicalize().unwrap().join("private");
    let path = root.join("service.sqlite");
    let clock = Arc::new(noko_clock::SystemClock);
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock.clone(),
        noko_redact::Redactor::new(),
    );
    let outputs = OutputStore::open(&root, db::open(&path, clock.as_ref()).unwrap()).unwrap();
    let (sender, _alerts) = mpsc::channel(8);
    f.supervisor = DroneSupervisor::new(
        store,
        outputs,
        f.launcher.clone(),
        Some(Arc::new(Remote)),
        sender,
        clock,
    );
    f.supervisor.set_teardown_grace(Duration::from_secs(2));
    f.supervisor.recover_on_start().await.unwrap();
    tokio::time::advance(Duration::from_secs(3)).await;
    tokio::task::yield_now().await;
    assert_eq!(f.supervisor.active_count().await, 1);
    assert_eq!(
        f.store.get(p.drone_id).unwrap().unwrap().state,
        DroneState::Starting
    );
}

#[tokio::test]
async fn recovery_launches_queued_remote_retry_with_matching_plan() {
    let mut f = remote_fixture();
    let mut p = plan();
    let record = DroneRecord {
        id: p.drone_id,
        topic: p.topic.clone(),
        attempt: p.attempt,
        state: DroneState::FailedError,
        placement: Placement::Remote {
            env_id: "node".into(),
        },
        origin: p.origin,
        launch_digest: p.digest.clone(),
        output_ref: None,
        followups: vec![],
        worktree: None,
        created_at: "now".into(),
        updated_at: "now".into(),
    };
    f.store.create_with_plan(&record, &p, i64::MAX).unwrap();
    let retry = f.store.new_attempt_with_plan(&mut p, i64::MAX).unwrap();
    assert_eq!(retry.state, DroneState::Queued);
    f.supervisor.recover_on_start().await.unwrap();
    let recovered = f.store.get(p.drone_id).unwrap().unwrap();
    assert_eq!(recovered.attempt, retry.attempt);
    assert_eq!(recovered.state, DroneState::Starting);
    assert!(
        f.store
            .delegation_accepted(p.drone_id, retry.attempt)
            .unwrap()
    );
    assert_eq!(f.supervisor.active_count().await, 1);
}
