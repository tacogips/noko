//! Per-drone supervision and lifecycle event handling.

pub mod instance;
use std::{
    collections::{HashMap, VecDeque},
    fs::File,
    sync::Arc,
    time::Duration,
};

use tokio::{
    sync::{Mutex, mpsc},
    task::JoinSet,
};
use tokio_util::sync::CancellationToken;

use crate::{
    caps::{Executor, ResolvedLaunchPlan},
    coalesce::{Alert, AlertKind},
    ids::{AttemptId, DroneId, EscalationRequestId, OutputRefId},
    launcher::{
        DelegateOutcome, DroneEventSink, DroneLauncher, DroneSignal, LaunchError, LaunchOutcome,
        RemoteDroneExecutor, RemoteError,
    },
    output_ref::{OutputError, OutputStore},
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    state::{
        DroneEvent, DroneFilter, DroneRecord, DroneState, DroneStore, EscalationAnswer,
        EscalationKind, EscalationRecord, EscalationStatus, Placement, StateError, step_drone,
    },
};

/// Default maximum lifetime for an attempt.
pub const DEFAULT_HARD_TIMEOUT: Duration = Duration::from_secs(4 * 60 * 60);

/// Default time to wait for a cancelled local launcher to stop.
pub const DEFAULT_TEARDOWN_GRACE: Duration = Duration::from_secs(5);

/// Most recent progress reported by a launcher.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgressSnapshot {
    pub seq: u64,
    pub step: Option<String>,
    pub elapsed_ms: u64,
}

/// Supervision failures.
#[derive(Debug, thiserror::Error)]
pub enum MonitorError {
    #[error(transparent)]
    State(#[from] StateError),
    #[error(transparent)]
    Output(#[from] OutputError),
    #[error(transparent)]
    Launch(#[from] LaunchError),
    #[error(transparent)]
    Remote(#[from] RemoteError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error("remote executor unavailable")]
    RemoteUnavailable,
    #[error("remote delegation rejected")]
    RemoteRejected,
    #[error("remote attempt delivery remains unresolved")]
    RemoteUncertain,
    #[error("drone is not actively monitored")]
    NotActive,
    #[error("drone is already actively monitored")]
    AlreadyActive,
    #[error("escalation is not pending")]
    NotPending,
    #[error("monitor task failed: {0}")]
    Task(String),
    #[error("invalid generated identifier")]
    InvalidId,
}

struct Active {
    attempt: AttemptId,
    placement: Placement,
    cancel: CancellationToken,
    sink: DroneEventSink,
    progress: Arc<Mutex<Option<ProgressSnapshot>>>,
}
struct Shared {
    store: Mutex<DroneStore>,
    outputs: Mutex<OutputStore>,
    launcher: Arc<dyn DroneLauncher>,
    remote: Option<Arc<dyn RemoteDroneExecutor>>,
    alerts: mpsc::Sender<Alert>,
    active: Mutex<HashMap<DroneId, Active>>,
    receipts: Mutex<Vec<DroneCompletionReceipt>>,
    answers: Mutex<()>,
    clock: Arc<dyn noko_clock::Clock>,
}

/// Result of resolving an escalation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AnswerDisposition {
    /// The answer was resolved without requesting another attempt.
    Resolved,
    /// The caller should invoke `retry` with an authorized launch plan.
    RetryRequested,
}

/// Owns one structured monitor task per active drone.
pub struct DroneSupervisor {
    shared: Arc<Shared>,
    tasks: JoinSet<Result<(), MonitorError>>,
    root: CancellationToken,
    teardown_grace: Duration,
}
impl DroneSupervisor {
    pub fn new(
        store: DroneStore,
        outputs: OutputStore,
        launcher: Arc<dyn DroneLauncher>,
        remote: Option<Arc<dyn RemoteDroneExecutor>>,
        alerts: mpsc::Sender<Alert>,
        clock: Arc<dyn noko_clock::Clock>,
    ) -> Self {
        Self {
            shared: Arc::new(Shared {
                store: Mutex::new(store),
                outputs: Mutex::new(outputs),
                launcher,
                remote,
                alerts,
                active: Mutex::new(HashMap::new()),
                receipts: Mutex::new(Vec::new()),
                answers: Mutex::new(()),
                clock,
            }),
            tasks: JoinSet::new(),
            root: CancellationToken::new(),
            teardown_grace: DEFAULT_TEARDOWN_GRACE,
        }
    }
    /// Configure the grace period for local launcher teardown.
    pub fn set_teardown_grace(&mut self, grace: Duration) {
        self.teardown_grace = grace;
    }
    /// Create and start an attempt with the default deadline.
    pub async fn spawn(
        &mut self,
        plan: ResolvedLaunchPlan,
        executor: Executor,
    ) -> Result<(), MonitorError> {
        self.spawn_with_timeout(plan, executor, DEFAULT_HARD_TIMEOUT)
            .await
    }
    /// Create and start an attempt with an explicit hard timeout.
    pub async fn spawn_with_timeout(
        &mut self,
        mut plan: ResolvedLaunchPlan,
        executor: Executor,
        timeout: Duration,
    ) -> Result<(), MonitorError> {
        plan.executor = executor.clone();
        let deadline = self
            .shared
            .clock
            .now()
            .timestamp_millis()
            .saturating_add(i64::try_from(timeout.as_millis()).unwrap_or(i64::MAX));
        let placement = placement(&executor);
        let now = self.shared.clock.now().to_rfc3339();
        let rec = DroneRecord {
            id: plan.drone_id,
            topic: plan.topic.clone(),
            attempt: plan.attempt,
            state: DroneState::Queued,
            placement: placement.clone(),
            origin: plan.origin,
            launch_digest: plan.digest.clone(),
            output_ref: None,
            followups: Vec::new(),
            worktree: None,
            created_at: now.clone(),
            updated_at: now,
        };
        {
            let mut store = self.shared.store.lock().await;
            store.create_with_plan(&rec, &plan, deadline)?;
            store.apply_event(rec.id, rec.attempt, &DroneEvent::Placed)?;
        }
        self.start(plan, placement, timeout, true).await
    }
    /// Explicitly create a new attempt for a terminal drone.
    pub async fn retry(
        &mut self,
        mut plan: ResolvedLaunchPlan,
        timeout: Duration,
    ) -> Result<AttemptId, MonitorError> {
        let active = self.shared.active.lock().await;
        if active.contains_key(&plan.drone_id) {
            return Err(MonitorError::AlreadyActive);
        }
        let mut store = self.shared.store.lock().await;
        let previous = store.get(plan.drone_id)?.ok_or(StateError::NotFound)?;
        let unresolved = matches!(previous.placement, Placement::Remote { .. })
            && store.node_lost(previous.id, previous.attempt)?;
        if unresolved {
            drop(store);
            let remote = self
                .shared
                .remote
                .as_ref()
                .ok_or(MonitorError::RemoteUnavailable)?;
            if tokio::time::timeout(
                self.teardown_grace,
                remote.query_attempt(previous.id, previous.attempt),
            )
            .await
            .unwrap_or(DelegateOutcome::Uncertain)
                != DelegateOutcome::Rejected
            {
                return Err(MonitorError::RemoteUncertain);
            }
            store = self.shared.store.lock().await;
        }
        let deadline = self
            .shared
            .clock
            .now()
            .timestamp_millis()
            .saturating_add(i64::try_from(timeout.as_millis()).unwrap_or(i64::MAX));
        let rec = store.new_attempt_with_plan(&mut plan, deadline)?;
        store.apply_event(rec.id, rec.attempt, &DroneEvent::Placed)?;
        drop(store);
        drop(active);
        self.start(plan, rec.placement, timeout, true).await?;
        Ok(rec.attempt)
    }
    async fn start(
        &mut self,
        plan: ResolvedLaunchPlan,
        placement: Placement,
        timeout: Duration,
        launch: bool,
    ) -> Result<(), MonitorError> {
        let mut awaiting_ack = false;
        if let Placement::Remote { env_id } = &placement
            && launch
        {
            let remote = self
                .shared
                .remote
                .as_ref()
                .ok_or(MonitorError::RemoteUnavailable)?;
            let outcome =
                tokio::time::timeout(self.teardown_grace, remote.delegate_outcome(&plan, env_id))
                    .await
                    .unwrap_or(DelegateOutcome::Uncertain);
            match outcome {
                DelegateOutcome::Accepted => {
                    self.shared.store.lock().await.apply_event(
                        plan.drone_id,
                        plan.attempt,
                        &DroneEvent::DelegationAccepted,
                    )?;
                }
                DelegateOutcome::Uncertain => awaiting_ack = true,
                DelegateOutcome::Rejected => {
                    self.shared.store.lock().await.apply_event(
                        plan.drone_id,
                        plan.attempt,
                        &DroneEvent::FailError,
                    )?;
                    return Err(MonitorError::RemoteRejected);
                }
            }
        }
        self.attach(
            plan.drone_id,
            plan.attempt,
            placement,
            timeout,
            Some(plan),
            awaiting_ack,
        )
        .await
    }
    async fn attach(
        &mut self,
        id: DroneId,
        attempt: AttemptId,
        placement: Placement,
        timeout: Duration,
        plan: Option<ResolvedLaunchPlan>,
        awaiting_ack: bool,
    ) -> Result<(), MonitorError> {
        let (sink, receiver) = DroneEventSink::channel();
        let cancel = self.root.child_token();
        let progress = Arc::new(Mutex::new(None));
        let mut active = self.shared.active.lock().await;
        if active.contains_key(&id) {
            return Err(MonitorError::AlreadyActive);
        }
        active.insert(
            id,
            Active {
                attempt,
                placement: placement.clone(),
                cancel: cancel.clone(),
                sink: sink.clone(),
                progress: progress.clone(),
            },
        );
        drop(active);
        let shared = self.shared.clone();
        let teardown_grace = self.teardown_grace;
        self.tasks.spawn(async move {
            let result = run_monitor(
                shared.clone(),
                id,
                attempt,
                placement,
                plan,
                sink,
                receiver,
                cancel,
                progress,
                timeout,
                teardown_grace,
                awaiting_ack,
            )
            .await;
            let mut active = shared.active.lock().await;
            if active
                .get(&id)
                .is_some_and(|entry| entry.attempt == attempt)
            {
                active.remove(&id);
            }
            result
        });
        Ok(())
    }
    /// Send a mesh signal to a reattached or delegated remote monitor.
    pub async fn ingest_remote_signal(
        &self,
        id: DroneId,
        attempt: AttemptId,
        signal: DroneSignal,
    ) -> Result<(), MonitorError> {
        let sink = {
            let active = self.shared.active.lock().await;
            let item = active.get(&id).ok_or(MonitorError::NotActive)?;
            if item.attempt != attempt || !matches!(item.placement, Placement::Remote { .. }) {
                return Err(MonitorError::NotActive);
            }
            item.sink.clone()
        };
        sink.send(signal).await.map_err(|_| MonitorError::NotActive)
    }
    /// Request cancellation; final state awaits teardown confirmation.
    pub async fn cancel(&self, id: DroneId) -> Result<(), MonitorError> {
        let (attempt, placement, cancel) = {
            let active = self.shared.active.lock().await;
            let item = active.get(&id).ok_or(MonitorError::NotActive)?;
            (item.attempt, item.placement.clone(), item.cancel.clone())
        };
        self.shared
            .store
            .lock()
            .await
            .apply_event(id, attempt, &DroneEvent::CancelRequested)?;
        match placement {
            Placement::Local => cancel.cancel(),
            Placement::Remote { .. } => {
                self.shared
                    .remote
                    .as_ref()
                    .ok_or(MonitorError::RemoteUnavailable)?
                    .cancel_remote(id, attempt)
                    .await?
            }
        }
        Ok(())
    }
    /// Delivery is at least once, keyed by `(drone, attempt, request_id)`.
    /// Receivers must treat repeated deliveries of that key as a no-op. Failed
    /// delivery remains pending, and a crash before resolution can cause a retry.
    /// A terminal escalation answered with option `retry` returns `RetryRequested`;
    /// the caller must invoke `retry` with the desired launch plan.
    pub async fn answer(
        &self,
        id: DroneId,
        request: EscalationRequestId,
        answer: EscalationAnswer,
    ) -> Result<AnswerDisposition, MonitorError> {
        let _serial = self.shared.answers.lock().await;
        let rec = self
            .shared
            .store
            .lock()
            .await
            .get(id)?
            .ok_or(StateError::NotFound)?;
        let escalation = self
            .shared
            .store
            .lock()
            .await
            .get_escalation(id, rec.attempt, &request)?
            .ok_or(MonitorError::NotPending)?;
        if escalation.status != EscalationStatus::Pending {
            return Err(MonitorError::NotPending);
        }
        let supervisor_escalation = rec.state.is_terminal()
            || matches!(
                escalation.kind,
                EscalationKind::StallExhausted | EscalationKind::HardTimeout
            );
        let retry_requested = supervisor_escalation
            && matches!(&answer, EscalationAnswer::OptionId(option) if option == "retry");
        if !supervisor_escalation {
            match &rec.placement {
                Placement::Local => {
                    self.shared
                        .launcher
                        .answer(id, rec.attempt, request.clone(), answer.clone())
                        .await?
                }
                Placement::Remote { .. } => {
                    self.shared
                        .remote
                        .as_ref()
                        .ok_or(MonitorError::RemoteUnavailable)?
                        .deliver_answer(id, rec.attempt, request.clone(), answer.clone())
                        .await?
                }
            }
        }
        let mut store = self.shared.store.lock().await;
        if store
            .resolve_escalation(id, rec.attempt, &request, answer)?
            .is_none()
        {
            return Err(MonitorError::NotPending);
        }
        if !supervisor_escalation {
            store.apply_event(id, rec.attempt, &DroneEvent::EscalationAnswered)?;
        }
        Ok(if retry_requested {
            AnswerDisposition::RetryRequested
        } else {
            AnswerDisposition::Resolved
        })
    }
    /// Fail interrupted local attempts and reattach remote attempts.
    pub async fn recover_on_start(&mut self) -> Result<(), MonitorError> {
        let records = self
            .shared
            .store
            .lock()
            .await
            .list(&DroneFilter::default())?;
        for rec in records.into_iter().filter(|r| !r.state.is_terminal()) {
            match rec.placement.clone() {
                Placement::Local => {
                    let mut store = self.shared.store.lock().await;
                    let unlaunched = matches!(rec.state, DroneState::Queued | DroneState::Starting)
                        && !store.launch_started(rec.id, rec.attempt)?;
                    let saved = if unlaunched {
                        store.launch_plan(rec.id)?
                    } else {
                        None
                    };
                    if let Some((plan, deadline)) =
                        saved.filter(|(plan, _)| plan.attempt == rec.attempt)
                    {
                        if rec.state == DroneState::Queued {
                            store.apply_event(rec.id, rec.attempt, &DroneEvent::Placed)?;
                        }
                        drop(store);
                        let remaining = Duration::from_millis(
                            u64::try_from(
                                deadline.saturating_sub(self.shared.clock.now().timestamp_millis()),
                            )
                            .unwrap_or(0),
                        );
                        self.start(plan, Placement::Local, remaining, true).await?;
                    } else {
                        store.apply_event(rec.id, rec.attempt, &DroneEvent::HostRestart)?;
                    }
                }
                placement @ Placement::Remote { .. } => {
                    if rec.state == DroneState::Queued {
                        let mut store = self.shared.store.lock().await;
                        let saved = store
                            .launch_plan(rec.id)?
                            .filter(|(plan, _)| plan.attempt == rec.attempt);
                        if let Some((plan, deadline)) = saved {
                            store.apply_event(rec.id, rec.attempt, &DroneEvent::Placed)?;
                            drop(store);
                            let remaining = Duration::from_millis(
                                u64::try_from(
                                    deadline
                                        .saturating_sub(self.shared.clock.now().timestamp_millis()),
                                )
                                .unwrap_or(0),
                            );
                            self.start(plan, placement, remaining, true).await?;
                        } else {
                            store.apply_event(rec.id, rec.attempt, &DroneEvent::HostRestart)?;
                        }
                        continue;
                    }
                    let store = self.shared.store.lock().await;
                    let deadline = store.launch_deadline(rec.id)?;
                    let awaiting_ack = rec.state == DroneState::Starting
                        && !store.delegation_accepted(rec.id, rec.attempt)?;
                    drop(store);
                    let remaining = deadline
                        .map(|deadline| {
                            Duration::from_millis(
                                u64::try_from(
                                    deadline
                                        .saturating_sub(self.shared.clock.now().timestamp_millis()),
                                )
                                .unwrap_or(0),
                            )
                        })
                        .unwrap_or(DEFAULT_HARD_TIMEOUT);
                    self.attach(
                        rec.id,
                        rec.attempt,
                        placement,
                        remaining,
                        None,
                        awaiting_ack,
                    )
                    .await?
                }
            }
        }
        Ok(())
    }
    pub async fn active_count(&self) -> usize {
        self.shared.active.lock().await.len()
    }
    pub async fn progress(&self, id: DroneId) -> Option<ProgressSnapshot> {
        let progress = self.shared.active.lock().await.get(&id)?.progress.clone();
        progress.lock().await.clone()
    }
    pub async fn take_receipts(&self) -> Vec<DroneCompletionReceipt> {
        std::mem::take(&mut *self.shared.receipts.lock().await)
    }
    /// Wait for a monitor to finish and report its result.
    pub async fn join_next(&mut self) -> Option<Result<(), MonitorError>> {
        self.tasks.join_next().await.map(|result| {
            result
                .map_err(|e| MonitorError::Task(e.to_string()))
                .and_then(|x| x)
        })
    }
}
fn placement(executor: &Executor) -> Placement {
    match executor {
        Executor::Local => Placement::Local,
        Executor::Remote(env_id) => Placement::Remote {
            env_id: env_id.clone(),
        },
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_monitor(
    shared: Arc<Shared>,
    id: DroneId,
    attempt: AttemptId,
    placement: Placement,
    plan: Option<ResolvedLaunchPlan>,
    sink: DroneEventSink,
    mut receiver: mpsc::Receiver<DroneSignal>,
    cancel: CancellationToken,
    progress: Arc<Mutex<Option<ProgressSnapshot>>>,
    timeout: Duration,
    teardown_grace: Duration,
    mut awaiting_ack: bool,
) -> Result<(), MonitorError> {
    let local = matches!(placement, Placement::Local);
    let launch = async {
        if let Some(plan) = plan.as_ref().filter(|_| local) {
            if let Err(error) =
                shared
                    .store
                    .lock()
                    .await
                    .apply_event(id, attempt, &DroneEvent::LaunchStarted)
            {
                return Some(Err(LaunchError(error.to_string())));
            }
            Some(shared.launcher.launch(plan, sink, cancel.clone()).await)
        } else {
            std::future::pending().await
        }
    };
    tokio::pin!(launch);
    let deadline = tokio::time::sleep(timeout);
    tokio::pin!(deadline);
    let mut pending = VecDeque::new();
    let reconcile = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(reconcile);
    let grace = tokio::time::sleep(teardown_grace);
    tokio::pin!(grace);
    let mut grace_active = awaiting_ack;
    let mut timed_out = false;
    let mut launch_done = false;
    let mut finished = false;
    let result: Result<(), MonitorError> = async { loop {
        if finished {
            let mut active = shared.active.lock().await;
            if active
                .get(&id)
                .is_some_and(|entry| entry.attempt == attempt)
            {
                active.remove(&id);
            }
            drop(active);
            if pending.is_empty() {
                return Ok(());
            }
        }
        tokio::select! {
            biased;
            () = &mut reconcile, if awaiting_ack && !finished => {
                let outcome = match shared.remote.as_ref() {
                    Some(remote) => tokio::time::timeout(Duration::from_secs(1), remote.query_attempt(id, attempt)).await.unwrap_or(DelegateOutcome::Uncertain),
                    None => DelegateOutcome::Uncertain,
                };
                match outcome {
                    DelegateOutcome::Accepted => {
                        shared.store.lock().await.apply_event(id, attempt, &DroneEvent::DelegationAccepted)?;
                        awaiting_ack = false; grace_active = false;
                    },
                    DelegateOutcome::Rejected => {
                        shared.store.lock().await.apply_event(id, attempt, &DroneEvent::FailError)?;
                        return Err(MonitorError::RemoteRejected);
                    }
                    DelegateOutcome::Uncertain => reconcile.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(1)),
                }
            }
            () = &mut deadline, if !timed_out && !finished => {
                while let Ok(signal) = receiver.try_recv() {
                    if local && matches!(signal, DroneSignal::Event(DroneEvent::CompleteOk)) { continue; }
                    let _ = handle_signal(&shared, id, attempt, signal, &progress, &mut pending).await?;
                }
                let state = shared.store.lock().await.get(id)?.ok_or(StateError::NotFound)?.state;
                if state.is_terminal() {
                    timed_out = true;
                    cancel.cancel();
                    if !grace_active {
                        grace.as_mut().reset(tokio::time::Instant::now() + teardown_grace);
                        grace_active = true;
                    }
                    continue;
                }
                cancel.cancel();
                let event = if awaiting_ack { DroneEvent::FailNodeLost } else { DroneEvent::FailError };
                shared.store.lock().await.apply_event(id, attempt, &event)?;
                open_escalation(&shared, id, attempt, generated_request("timeout")?, EscalationKind::HardTimeout, &mut pending).await?;
                timed_out = true;
                if let Placement::Remote { .. } = placement {
                    shared.remote.as_ref().ok_or(MonitorError::RemoteUnavailable)?.cancel_remote(id, attempt).await?;
                    finished = true;
                } else if launch_done {
                    finished = true;
                } else {
                    grace.as_mut().reset(tokio::time::Instant::now() + teardown_grace);
                    grace_active = true;
                }
            }
            () = &mut grace, if grace_active && !finished => {
                if !local {
                    shared.store.lock().await.apply_event(id, attempt, &DroneEvent::FailNodeLost)?;
                }
                finished = true;
            }
            permit = shared.alerts.reserve(), if !pending.is_empty() => {
                let permit = permit.map_err(|_| MonitorError::Task("alert receiver closed".into()))?;
                if let Some(alert) = pending.pop_front() { permit.send(alert); }
            }
            signal = receiver.recv(), if !finished => {
                let Some(signal) = signal else { return Err(MonitorError::NotActive); };
                if local && matches!(signal, DroneSignal::Event(DroneEvent::CompleteOk)) { continue; }
                if !local && matches!(signal, DroneSignal::Event(DroneEvent::NodeLost)) {
                    grace.as_mut().reset(tokio::time::Instant::now() + teardown_grace);
                    grace_active = true;
                } else if !local && matches!(signal, DroneSignal::Event(DroneEvent::NodeReconnected)) {
                    grace_active = false;
                }
                if handle_signal(&shared, id, attempt, signal, &progress, &mut pending).await? {
                    if !local || launch_done { finished = true; } else {
                        cancel.cancel();
                        grace.as_mut().reset(tokio::time::Instant::now() + teardown_grace);
                        grace_active = true;
                    }
                }
            }
            outcome = &mut launch, if !launch_done && !finished => {
                launch_done = true;
                while let Ok(signal) = receiver.try_recv() {
                    if !matches!(signal, DroneSignal::Event(DroneEvent::CompleteOk)) {
                        let _ = handle_signal(&shared, id, attempt, signal, &progress, &mut pending).await?;
                    }
                }
                let state = shared.store.lock().await.get(id)?.ok_or(StateError::NotFound)?.state;
                if state == DroneState::Cancelling {
                    // Resolving the local launch future confirms teardown has drained.
                    shared.store.lock().await.apply_event(id, attempt, &DroneEvent::CancelTeardownConfirmed)?;
                    finished = true;
                } else {
                    match outcome {
                        Some(Ok(outcome)) => { if !timed_out { finish_local(&shared, id, attempt, outcome).await?; } finished = true; }
                        Some(Err(error)) => {
                            if !state.is_terminal() {
                                shared.store.lock().await.apply_event(id, attempt, &DroneEvent::FailError)?;
                                return Err(error.into());
                            }
                            finished = true;
                        }
                        None => unreachable!(),
                    }
                }
            }
        }
    }}.await;
    if result.is_err() {
        let mut active = shared.active.lock().await;
        if active
            .get(&id)
            .is_some_and(|entry| entry.attempt == attempt)
        {
            active.remove(&id);
        }
        drop(active);
        while let Some(alert) = pending.pop_front() {
            if let Err(error) = shared.alerts.try_send(alert) {
                eprintln!("dropping alert during monitor teardown: {error}");
            }
        }
    }
    result
}
async fn handle_signal(
    shared: &Shared,
    id: DroneId,
    attempt: AttemptId,
    signal: DroneSignal,
    progress: &Mutex<Option<ProgressSnapshot>>,
    pending: &mut VecDeque<Alert>,
) -> Result<bool, MonitorError> {
    match signal {
        DroneSignal::Progress {
            seq,
            step,
            elapsed_ms,
        } => {
            let mut current = progress.lock().await;
            if current.as_ref().is_none_or(|p| seq > p.seq) {
                *current = Some(ProgressSnapshot {
                    seq,
                    step,
                    elapsed_ms,
                });
            }
            Ok(false)
        }
        DroneSignal::Escalation { request_id, kind } => {
            open_escalation(shared, id, attempt, request_id, kind, pending).await?;
            Ok(false)
        }
        DroneSignal::Event(event) => {
            let previous = shared
                .store
                .lock()
                .await
                .get(id)?
                .ok_or(StateError::NotFound)?
                .state;
            let rec = shared.store.lock().await.apply_event(id, attempt, &event)?;
            if let Some(rec) = rec {
                if previous != DroneState::FailedStalled && rec.state == DroneState::FailedStalled {
                    open_escalation(
                        shared,
                        id,
                        attempt,
                        generated_request("stall")?,
                        EscalationKind::StallExhausted,
                        pending,
                    )
                    .await?;
                }
                Ok(rec.state.is_terminal())
            } else {
                Ok(false)
            }
        }
    }
}
fn generated_request(prefix: &str) -> Result<EscalationRequestId, MonitorError> {
    format!("{prefix}-{}", uuid::Uuid::now_v7())
        .parse()
        .map_err(|_| MonitorError::InvalidId)
}
async fn open_escalation(
    shared: &Shared,
    id: DroneId,
    attempt: AttemptId,
    request_id: EscalationRequestId,
    kind: EscalationKind,
    pending: &mut VecDeque<Alert>,
) -> Result<(), MonitorError> {
    let alert = match &kind {
        EscalationKind::Permission { .. } => AlertKind::PermissionRequested,
        EscalationKind::Question { .. } => AlertKind::QuestionRequested,
        EscalationKind::StallExhausted => AlertKind::StallExhausted,
        EscalationKind::HardTimeout => AlertKind::HardTimeout,
        EscalationKind::QuotaExhausted { .. } => AlertKind::QuotaExhausted,
        EscalationKind::NodeDisconnected { .. } => AlertKind::NodeDisconnected,
    };
    let mut store = shared.store.lock().await;
    let record = EscalationRecord {
        drone: id,
        attempt,
        request_id,
        kind,
        status: EscalationStatus::Pending,
    };
    if let Err(error) = store.create_escalation(&record) {
        // Remote ingress persists before acknowledging the sender. Accept that
        // same pending record when its signal reaches the supervisor.
        if store
            .get_escalation(id, attempt, &record.request_id)?
            .as_ref()
            != Some(&record)
        {
            return Err(error.into());
        }
    }
    pending.push_back(Alert {
        drone_id: id,
        kind: alert,
    });
    store.apply_event(id, attempt, &DroneEvent::EscalationOpened)?;
    Ok(())
}
async fn finish_local(
    shared: &Shared,
    id: DroneId,
    attempt: AttemptId,
    outcome: LaunchOutcome,
) -> Result<(), MonitorError> {
    // Serialize the state decision with cancellation and commit so the receipt
    // describes the terminal state that will actually be persisted.
    let mut store = shared.store.lock().await;
    let rec = store.get(id)?.ok_or(StateError::NotFound)?;
    if rec.state.is_terminal() {
        return Ok(());
    }
    let outcome_event = match outcome.terminal {
        DroneTerminalStatus::Completed => DroneEvent::CompleteOk,
        DroneTerminalStatus::Cancelled => DroneEvent::CancelTeardownConfirmed,
        DroneTerminalStatus::FailedStalled | DroneTerminalStatus::FailedError => {
            DroneEvent::FailError
        }
    };
    let event = if step_drone(rec.state, &outcome_event).is_terminal() {
        outcome_event
    } else if rec.state == DroneState::Cancelling {
        DroneEvent::CancelTeardownConfirmed
    } else {
        DroneEvent::FailError
    };
    let status = match step_drone(rec.state, &event) {
        DroneState::Completed => DroneTerminalStatus::Completed,
        DroneState::Cancelled => DroneTerminalStatus::Cancelled,
        DroneState::FailedStalled => DroneTerminalStatus::FailedStalled,
        DroneState::FailedError => DroneTerminalStatus::FailedError,
        _ => unreachable!("local completion must select a terminal event"),
    };
    // OutputStore::commit replaces this placeholder with the persisted reference.
    let output_ref =
        OutputRefId::try_from(uuid::Uuid::now_v7()).map_err(|_| MonitorError::InvalidId)?;
    let receipt = DroneCompletionReceipt {
        drone_id: id,
        topic: rec.topic.clone(),
        status,
        exit_code: outcome.exit_code,
        steps_completed: outcome.steps_completed,
        artifact_count: u32::try_from(outcome.artifacts.len()).unwrap_or(u32::MAX),
        output_ref,
    };
    let mut outputs = shared.outputs.lock().await;
    outputs.commit_default(
        id,
        attempt,
        &rec.topic,
        &outcome.output.media_type,
        File::open(outcome.output.path)?,
        receipt,
    )?;
    let receipt = outputs.issue_receipt(id, attempt)?;
    drop(outputs);
    store.apply_event(id, attempt, &event)?;
    drop(store);
    if let Some(receipt) = receipt {
        shared.receipts.lock().await.push(receipt);
    }
    Ok(())
}
