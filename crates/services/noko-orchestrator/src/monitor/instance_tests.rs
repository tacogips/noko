use super::*;
use std::sync::Mutex;

#[tokio::test(flavor = "current_thread")]
async fn target_calls_do_not_block_the_async_executor() {
    let target: Arc<dyn MonitorTarget> = Arc::new(Target::default());
    let (send, receive) = std::sync::mpsc::channel();
    let release = tokio::spawn(async move {
        tokio::task::yield_now().await;
        send.send(()).unwrap();
    });
    target_call(target, move |_| {
        receive
            .recv_timeout(Duration::from_secs(2))
            .map_err(|error| error.to_string())
    })
    .await
    .unwrap();
    release.await.unwrap();
}

#[derive(Default)]
struct Target {
    state: Mutex<State>,
}
#[derive(Default)]
struct State {
    epoch: u64,
    attached: bool,
    inspections: u32,
    restarts: u32,
    interventions: u32,
    escalations: u32,
    drained: bool,
    fail_drain: bool,
    observation: Option<Observation>,
    bundle: String,
    handover: Option<String>,
    observe_failures: u32,
}
impl MonitorTarget for Target {
    fn attach(&self) -> Result<u64, String> {
        let mut s = self.state.lock().unwrap();
        s.epoch += 1;
        s.attached = true;
        Ok(s.epoch)
    }
    fn observe(&self, _: u64) -> Result<Observation, String> {
        let mut s = self.state.lock().unwrap();
        s.inspections += 1;
        if s.observe_failures > 0 {
            s.observe_failures -= 1;
            return Err("transient".into());
        }
        Ok(s.observation.unwrap_or(Observation::Healthy))
    }
    fn intervene(&self, _: u64) -> Result<(), String> {
        self.state.lock().unwrap().interventions += 1;
        Ok(())
    }
    fn reserve_restart(&self, _: u64, limit: u32) -> Result<bool, String> {
        let mut s = self.state.lock().unwrap();
        if s.restarts >= limit {
            return Ok(false);
        }
        s.restarts += 1;
        Ok(true)
    }
    fn cancel_and_drain(&self, _: u64) -> Result<(), String> {
        let mut s = self.state.lock().unwrap();
        if s.fail_drain {
            return Err("drain failed".into());
        }
        s.drained = true;
        Ok(())
    }
    fn handover(&self, _: u64) -> Result<String, String> {
        Ok(self
            .state
            .lock()
            .unwrap()
            .handover
            .clone()
            .unwrap_or_else(|| "log secret-value".into()))
    }
    fn restart(&self, _: u64, bundle: &str) -> Result<(), String> {
        let mut s = self.state.lock().unwrap();
        assert!(s.drained);
        s.bundle = bundle.into();
        Ok(())
    }
    fn escalate(&self, _: u64) -> Result<(), String> {
        self.state.lock().unwrap().escalations += 1;
        Ok(())
    }
    fn detach(&self, _: u64) -> Result<(), String> {
        self.state.lock().unwrap().attached = false;
        Ok(())
    }
}

async fn wait_for_waiter(clock: &noko_clock::FakeClock) {
    for _ in 0..2000 {
        if clock.pending_waiters() != 0 {
            return;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    panic!("monitor did not register timer");
}

#[tokio::test]
async fn serve_lifecycle_interval_cleanup_and_resume() {
    let clock = Arc::new(noko_clock::FakeClock::new(noko_clock::SystemClock.now()));
    let target = Arc::new(Target::default());
    let cancel = CancellationToken::new();
    for mode in [MonitorMode::DirectRun, MonitorMode::SystemSupervisor] {
        monitor_instance(
            mode,
            true,
            target.clone(),
            clock.clone(),
            Redactor::new(),
            MonitorConfig::default(),
            cancel.clone(),
        )
        .await
        .unwrap();
    }
    assert_eq!(target.state.lock().unwrap().epoch, 0);
    let task = tokio::spawn(monitor_instance(
        MonitorMode::Serve,
        true,
        target.clone(),
        clock.clone(),
        Redactor::new(),
        MonitorConfig::default(),
        cancel.clone(),
    ));
    wait_for_waiter(&clock).await;
    assert!(target.state.lock().unwrap().attached);
    clock.advance(DEFAULT_INTERVAL - Duration::from_secs(1));
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    assert_eq!(target.state.lock().unwrap().inspections, 0);
    clock.advance(Duration::from_secs(1));
    wait_for_inspections(&target, 1).await;
    target.state.lock().unwrap().observation = Some(Observation::Terminal);
    wait_for_waiter(&clock).await;
    clock.advance(DEFAULT_INTERVAL);
    task.await.unwrap().unwrap();
    assert!(!target.state.lock().unwrap().attached);
    let resumed_cancel = CancellationToken::new();
    let resumed = tokio::spawn(monitor_instance(
        MonitorMode::Serve,
        true,
        target.clone(),
        clock.clone(),
        Redactor::new(),
        MonitorConfig::default(),
        resumed_cancel.clone(),
    ));
    wait_for_waiter(&clock).await;
    assert_eq!(target.state.lock().unwrap().epoch, 2);
    resumed_cancel.cancel();
    resumed.await.unwrap().unwrap();
    assert!(!target.state.lock().unwrap().attached);
}
async fn wait_for_inspections(target: &Target, count: u32) {
    for _ in 0..2000 {
        if target.state.lock().unwrap().inspections >= count {
            return;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    panic!("monitor did not inspect");
}

#[test]
fn restart_redacts_and_requires_teardown_and_enforces_limit() {
    let target = Target::default();
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    assert!(!restart(&target, 1, 1, &redactor).unwrap());
    assert_eq!(target.state.lock().unwrap().bundle, "log [REDACTED]");
    assert!(restart(&target, 1, 1, &redactor).unwrap());
    assert_eq!(target.state.lock().unwrap().escalations, 1);
    let blocked = Target::default();
    blocked.state.lock().unwrap().fail_drain = true;
    assert!(restart(&blocked, 1, 1, &redactor).is_err());
    assert!(blocked.state.lock().unwrap().bundle.is_empty());
}

#[tokio::test]
async fn retries_observation_and_intervenes_then_escalates_once() {
    let clock = Arc::new(noko_clock::FakeClock::new(noko_clock::SystemClock.now()));
    let target = Arc::new(Target::default());
    {
        let mut state = target.state.lock().unwrap();
        state.observe_failures = 1;
        state.observation = Some(Observation::Anomaly);
    }
    let interval = Duration::from_secs(7);
    let task = tokio::spawn(monitor_instance(
        MonitorMode::Serve,
        true,
        target.clone(),
        clock.clone(),
        Redactor::new(),
        MonitorConfig {
            interval,
            max_instance_restarts: 0,
        },
        CancellationToken::new(),
    ));
    wait_for_waiter(&clock).await;
    clock.advance(interval);
    wait_for_inspections(&target, 1).await;
    wait_for_waiter(&clock).await;
    clock.advance(interval);
    wait_for_inspections(&target, 2).await;
    wait_for_waiter(&clock).await;
    assert_eq!(target.state.lock().unwrap().interventions, 1);
    target.state.lock().unwrap().observation = Some(Observation::StallExhausted);
    clock.advance(interval);
    task.await.unwrap().unwrap();
    let state = target.state.lock().unwrap();
    assert_eq!(state.escalations, 1);
    assert!(!state.attached);
}

#[test]
fn handover_is_redacted_and_bounded() {
    let target = Target::default();
    target.state.lock().unwrap().handover =
        Some(format!("secret-value{}", "x".repeat(MAX_HANDOVER_BYTES)));
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    assert!(!restart(&target, 1, 1, &redactor).unwrap());
    let state = target.state.lock().unwrap();
    assert!(state.bundle.starts_with("[REDACTED]"));
    assert_eq!(state.bundle.len(), MAX_HANDOVER_BYTES);
}

#[test]
fn handover_limit_preserves_utf8_boundary() {
    let target = Target::default();
    target.state.lock().unwrap().handover =
        Some(format!("{}é", "x".repeat(MAX_HANDOVER_BYTES - 1)));
    assert!(!restart(&target, 1, 1, &Redactor::new()).unwrap());
    let state = target.state.lock().unwrap();
    assert_eq!(state.bundle.len(), MAX_HANDOVER_BYTES - 1);
    assert!(state.bundle.chars().all(|ch| ch == 'x'));
}

#[tokio::test]
async fn repeated_observation_errors_escalate_and_detach() {
    let clock = Arc::new(noko_clock::FakeClock::new(noko_clock::SystemClock.now()));
    let target = Arc::new(Target::default());
    target.state.lock().unwrap().observe_failures = MAX_OBSERVATION_FAILURES;
    let interval = Duration::from_secs(7);
    let task = tokio::spawn(monitor_instance(
        MonitorMode::Serve,
        true,
        target.clone(),
        clock.clone(),
        Redactor::new(),
        MonitorConfig {
            interval,
            max_instance_restarts: 0,
        },
        CancellationToken::new(),
    ));
    for count in 1..=MAX_OBSERVATION_FAILURES {
        wait_for_waiter(&clock).await;
        clock.advance(interval);
        wait_for_inspections(&target, count).await;
    }
    assert!(task.await.unwrap().is_err());
    let state = target.state.lock().unwrap();
    assert_eq!(state.escalations, 1);
    assert!(!state.attached);
}

#[test]
fn observation_warning_redacts_error_and_reports_failure_count() {
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    let warning = observation_warning(2, "failed secret-value", &redactor);
    assert_eq!(
        warning,
        "monitor observation failed (2/3): failed [REDACTED]"
    );
}

#[tokio::test]
async fn successful_observation_resets_consecutive_failure_count() {
    let clock = Arc::new(noko_clock::FakeClock::new(noko_clock::SystemClock.now()));
    let target = Arc::new(Target::default());
    target.state.lock().unwrap().observe_failures = 2;
    let cancel = CancellationToken::new();
    let interval = Duration::from_secs(7);
    let task = tokio::spawn(monitor_instance(
        MonitorMode::Serve,
        true,
        target.clone(),
        clock.clone(),
        Redactor::new(),
        MonitorConfig {
            interval,
            max_instance_restarts: 0,
        },
        cancel.clone(),
    ));
    for count in 1..=3 {
        wait_for_waiter(&clock).await;
        clock.advance(interval);
        wait_for_inspections(&target, count).await;
    }
    target.state.lock().unwrap().observe_failures = 2;
    for count in 4..=5 {
        wait_for_waiter(&clock).await;
        clock.advance(interval);
        wait_for_inspections(&target, count).await;
    }
    assert_eq!(target.state.lock().unwrap().escalations, 0);
    cancel.cancel();
    task.await.unwrap().unwrap();
}
