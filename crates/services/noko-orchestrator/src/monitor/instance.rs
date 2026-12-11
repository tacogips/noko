//! Serve-only, ephemeral supervision of a workflow instance.
//!
//! The target authority owns the durable counters and enforces idempotency and
//! fencing. The monitor holds no authoritative state and never writes a workspace.
use std::{sync::Arc, time::Duration};

use noko_clock::Clock;
use noko_redact::Redactor;
use tokio_util::sync::CancellationToken;

/// Default coarse instance-level inspection interval.
pub const DEFAULT_INTERVAL: Duration = Duration::from_secs(15 * 60);
/// Maximum handover text in UTF-8 bytes after redaction.
pub const MAX_HANDOVER_BYTES: usize = 16 * 1024;
/// Consecutive observation failures before reporting an escalation.
pub const MAX_OBSERVATION_FAILURES: u32 = 3;

/// Execution context. Supervisor instances must not recursively attach monitors.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MonitorMode {
    Serve,
    DirectRun,
    SystemSupervisor,
}

/// An observation made by the target authority after D18 has had priority.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Observation {
    Healthy,
    Anomaly,
    InterventionFailed,
    StallExhausted,
    Terminal,
}

/// Durable target authority. Each mutation must be atomic and idempotent for
/// the supplied epoch, and must reject stale epochs. A restart reservation must
/// persist the limit and increment before cancellation or launch.
pub trait MonitorTarget: Send + Sync {
    /// Allocate and persist a fresh monitor epoch on the target record.
    fn attach(&self) -> Result<u64, String>;
    fn observe(&self, epoch: u64) -> Result<Observation, String>;
    fn intervene(&self, epoch: u64) -> Result<(), String>;
    /// Reserve one restart durably; false means the limit has been reached.
    fn reserve_restart(&self, epoch: u64, limit: u32) -> Result<bool, String>;
    /// Cancel and drain the old execution, returning only after confirmed stop.
    fn cancel_and_drain(&self, epoch: u64) -> Result<(), String>;
    /// Collect context, logs, and checkpoint references after teardown.
    fn handover(&self, epoch: u64) -> Result<String, String>;
    /// Launch only if the epoch and confirmed teardown fence still match.
    fn restart(&self, epoch: u64, redacted_handover: &str) -> Result<(), String>;
    fn escalate(&self, epoch: u64) -> Result<(), String>;
    /// Delete the ephemeral attachment, without deleting target counters.
    fn detach(&self, epoch: u64) -> Result<(), String>;
}

/// Configuration supplied by the serve composition root.
#[derive(Debug, Clone, Copy)]
pub struct MonitorConfig {
    pub interval: Duration,
    pub max_instance_restarts: u32,
}
impl Default for MonitorConfig {
    fn default() -> Self {
        Self {
            interval: DEFAULT_INTERVAL,
            max_instance_restarts: 3,
        }
    }
}

/// Attach only for opted-in serve targets. The future owns the ephemeral
/// attachment and always attempts cleanup on cancellation, termination or error.
pub async fn monitor_instance(
    mode: MonitorMode,
    enabled: bool,
    target: Arc<dyn MonitorTarget>,
    clock: Arc<dyn Clock>,
    redactor: Redactor,
    config: MonitorConfig,
    cancel: CancellationToken,
) -> Result<(), String> {
    if mode != MonitorMode::Serve || !enabled {
        return Ok(());
    }
    if config.interval.is_zero() {
        return Err("monitor interval must be nonzero".into());
    }
    let epoch = target_call(target.clone(), |target| target.attach())
        .await
        .map_err(|error| redactor.redact_str(&error))?;
    let mut observation_failures = 0_u32;
    let result = loop {
        tokio::select! {
            () = cancel.cancelled() => break Ok(()),
            () = clock.sleep(config.interval) => {}
        }
        let observation =
            match target_call(target.clone(), move |target| target.observe(epoch)).await {
                Ok(observation) => {
                    observation_failures = 0;
                    observation
                }
                Err(error) => {
                    observation_failures += 1;
                    eprintln!(
                        "{}",
                        observation_warning(observation_failures, &error, &redactor)
                    );
                    if observation_failures >= MAX_OBSERVATION_FAILURES {
                        let escalation =
                            target_call(target.clone(), move |target| target.escalate(epoch)).await;
                        break match escalation {
                            Ok(()) => Err(redactor.redact_str(&error)),
                            Err(escalation_error) => Err(format!(
                                "{}; escalation failed: {}",
                                redactor.redact_str(&error),
                                redactor.redact_str(&escalation_error)
                            )),
                        };
                    }
                    continue;
                }
            };
        let step = match observation {
            Observation::Healthy => Ok(false),
            Observation::Terminal => Ok(true),
            Observation::Anomaly => {
                target_call(target.clone(), move |target| target.intervene(epoch))
                    .await
                    .map(|()| false)
            }
            Observation::InterventionFailed | Observation::StallExhausted => {
                let redactor = redactor.clone();
                target_call(target.clone(), move |target| {
                    restart(target, epoch, config.max_instance_restarts, &redactor)
                })
                .await
            }
        };
        match step {
            Ok(true) => break Ok(()),
            Ok(false) => {}
            Err(error) => {
                let error = redactor.redact_str(&error);
                break match target_call(target.clone(), move |target| target.escalate(epoch)).await
                {
                    Ok(()) => Err(error),
                    Err(escalation_error) => Err(format!(
                        "{error}; escalation failed: {}",
                        redactor.redact_str(&escalation_error)
                    )),
                };
            }
        }
    };
    let cleanup = target_call(target, move |target| target.detach(epoch))
        .await
        .map_err(|error| redactor.redact_str(&error));
    match (result, cleanup) {
        (Err(error), Err(cleanup_error)) => Err(format!("{error}; detach failed: {cleanup_error}")),
        (Err(error), _) | (_, Err(error)) => Err(error),
        (Ok(()), Ok(())) => Ok(()),
    }
}

async fn target_call<T: Send + 'static>(
    target: Arc<dyn MonitorTarget>,
    operation: impl FnOnce(&dyn MonitorTarget) -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    tokio::task::spawn_blocking(move || operation(&*target))
        .await
        .map_err(|error| format!("monitor target task failed: {error}"))?
}

fn observation_warning(failures: u32, error: &str, redactor: &Redactor) -> String {
    format!(
        "monitor observation failed ({failures}/{MAX_OBSERVATION_FAILURES}): {}",
        redactor.redact_str(error)
    )
}

fn restart(
    target: &dyn MonitorTarget,
    epoch: u64,
    limit: u32,
    redactor: &Redactor,
) -> Result<bool, String> {
    if !target.reserve_restart(epoch, limit)? {
        target.escalate(epoch)?;
        return Ok(true);
    }
    target.cancel_and_drain(epoch)?;
    let bundle = redactor.redact_str(&target.handover(epoch)?);
    let mut end = bundle.len().min(MAX_HANDOVER_BYTES);
    while !bundle.is_char_boundary(end) {
        end -= 1;
    }
    target.restart(epoch, &bundle[..end])?;
    Ok(false)
}

#[cfg(test)]
#[path = "instance_tests.rs"]
mod tests;
