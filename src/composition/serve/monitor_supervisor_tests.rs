use super::*;
use noko_clock::{Clock, FakeClock, SystemClock};
use noko_orchestrator::monitor::instance::Observation;
use std::{sync::Mutex, time::Duration};

#[derive(Default)]
struct State {
    epoch: u64,
    attached: bool,
    inspections: u32,
    bundle: String,
    fail_attach: bool,
    terminal: bool,
    limit_reached: bool,
    escalations: u32,
}
#[derive(Default)]
struct Target(Mutex<State>);
impl MonitorTarget for Target {
    fn attach(&self) -> Result<u64, String> {
        let mut s = self.0.lock().unwrap();
        if s.fail_attach {
            return Err("attach secret-value".into());
        }
        s.epoch += 1;
        s.attached = true;
        Ok(s.epoch)
    }
    fn observe(&self, _: u64) -> Result<Observation, String> {
        let mut state = self.0.lock().unwrap();
        state.inspections += 1;
        Ok(if state.terminal {
            Observation::Terminal
        } else {
            Observation::InterventionFailed
        })
    }
    fn intervene(&self, _: u64) -> Result<(), String> {
        Ok(())
    }
    fn reserve_restart(&self, _: u64, _: u32) -> Result<bool, String> {
        Ok(!self.0.lock().unwrap().limit_reached)
    }
    fn cancel_and_drain(&self, _: u64) -> Result<(), String> {
        Ok(())
    }
    fn handover(&self, _: u64) -> Result<String, String> {
        Ok("synthetic secret-value".into())
    }
    fn restart(&self, _: u64, bundle: &str) -> Result<(), String> {
        self.0.lock().unwrap().bundle = bundle.into();
        Ok(())
    }
    fn escalate(&self, _: u64) -> Result<(), String> {
        self.0.lock().unwrap().escalations += 1;
        Ok(())
    }
    fn detach(&self, _: u64) -> Result<(), String> {
        self.0.lock().unwrap().attached = false;
        Ok(())
    }
}
async fn wait_until(predicate: impl Fn() -> bool) {
    for _ in 0..1000 {
        if predicate() {
            return;
        }
        tokio::task::yield_now().await;
    }
    panic!("monitor did not reach expected state");
}
#[tokio::test]
async fn serve_monitor_replaces_epoch_and_detaches_on_stop() {
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let target = Arc::new(Target::default());
    let cancel = CancellationToken::new();
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    let mut supervisor = MonitorSupervisor::new(cancel.clone(), clock.clone(), redactor);
    let config = MonitorConfig {
        interval: Duration::from_secs(42),
        ..Default::default()
    };
    supervisor
        .on_forced_resume("target".into(), false, target.clone(), config)
        .await
        .unwrap();
    assert_eq!(target.0.lock().unwrap().epoch, 0);
    supervisor
        .on_forced_resume("target".into(), true, target.clone(), config)
        .await
        .unwrap();
    wait_until(|| clock.pending_waiters() == 1).await;
    clock.advance(Duration::from_secs(41));
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
    assert_eq!(target.0.lock().unwrap().inspections, 0);
    clock.advance(Duration::from_secs(1));
    wait_until(|| !target.0.lock().unwrap().bundle.is_empty()).await;
    assert_eq!(target.0.lock().unwrap().inspections, 1);
    assert_eq!(target.0.lock().unwrap().bundle, "synthetic [REDACTED]");
    supervisor
        .on_forced_resume("target".into(), true, target.clone(), config)
        .await
        .unwrap();
    wait_until(|| clock.pending_waiters() == 1).await;
    assert_eq!(target.0.lock().unwrap().epoch, 2);
    cancel.cancel();
    supervisor.shutdown().await.unwrap();
    assert!(!target.0.lock().unwrap().attached);
}

#[tokio::test]
async fn attach_failure_is_reported_and_does_not_block_recreation() {
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let target = Arc::new(Target::default());
    target.0.lock().unwrap().fail_attach = true;
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    let mut supervisor = MonitorSupervisor::new(CancellationToken::new(), clock.clone(), redactor);
    let config = MonitorConfig::default();
    supervisor
        .on_forced_resume("id".into(), true, target.clone(), config)
        .await
        .unwrap();
    wait_until(|| supervisor.attachments.get("id").unwrap().task.is_finished()).await;
    target.0.lock().unwrap().fail_attach = false;
    supervisor
        .on_forced_resume("id".into(), true, target.clone(), config)
        .await
        .unwrap();
    wait_until(|| clock.pending_waiters() == 1).await;
    assert!(target.0.lock().unwrap().attached);
    supervisor.shutdown().await.unwrap();
}

#[tokio::test]
async fn shutdown_reports_redacted_attachment_error() {
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let target = Arc::new(Target::default());
    target.0.lock().unwrap().fail_attach = true;
    let mut redactor = Redactor::new();
    redactor.register_secret("secret-value");
    let mut supervisor = MonitorSupervisor::new(CancellationToken::new(), clock, redactor);
    supervisor
        .on_forced_resume("id".into(), true, target, MonitorConfig::default())
        .await
        .unwrap();
    let error = supervisor.shutdown().await.unwrap_err();
    assert!(error.contains("id"));
    assert!(error.contains("attach [REDACTED]"));
    assert!(!error.contains("secret-value"));
}

#[tokio::test]
async fn terminal_and_restart_limit_clean_up_attachments() {
    for terminal in [true, false] {
        let clock = Arc::new(FakeClock::new(SystemClock.now()));
        let target = Arc::new(Target::default());
        {
            let mut state = target.0.lock().unwrap();
            state.terminal = terminal;
            state.limit_reached = true;
        }
        let mut supervisor =
            MonitorSupervisor::new(CancellationToken::new(), clock.clone(), Redactor::new());
        supervisor
            .on_forced_resume("id".into(), true, target.clone(), MonitorConfig::default())
            .await
            .unwrap();
        wait_until(|| clock.pending_waiters() == 1).await;
        clock.advance(noko_orchestrator::monitor::instance::DEFAULT_INTERVAL);
        wait_until(|| !target.0.lock().unwrap().attached).await;
        assert_eq!(target.0.lock().unwrap().escalations, u32::from(!terminal));
        supervisor.shutdown().await.unwrap();
    }
}
