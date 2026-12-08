//! Restart supervision for a single event source.
//!
//! Credential-bearing ("sensitive") sources restart when their runtime
//! environment changes, and after a runtime error with bounded exponential
//! backoff. Webhooky is the exception for errors: its stream supervisor already
//! retries transient failures and only returns fail-closed refusals, which wait
//! for a granted environment name to change.
use crate::{
    EventDispatcher, EventError, EventRule, EventSourceSpec, serve::environment_affects,
    sources::registry::EventSource,
};
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use tokio::{sync::watch, time::Instant};
use tokio_util::sync::CancellationToken;

pub(crate) type Environment = Option<Arc<BTreeMap<String, Option<String>>>>;
pub(crate) type Build =
    Arc<dyn Fn(Environment) -> Result<Arc<dyn EventSource>, EventError> + Send + Sync>;

const INITIAL_DELAY: Duration = Duration::from_secs(1);
const MAXIMUM_DELAY: Duration = Duration::from_secs(60);
/// A run lasting this long counts as healthy and forgets earlier failures.
const HEALTHY_RUN: Duration = Duration::from_secs(60);

/// Doubling restart delay with a ceiling.
#[derive(Debug)]
struct RestartBackoff {
    next: Duration,
}
impl Default for RestartBackoff {
    fn default() -> Self {
        Self {
            next: INITIAL_DELAY,
        }
    }
}
impl RestartBackoff {
    /// The delay before restarting after a failure of a run that lasted `ran_for`.
    fn delay_after_failure(&mut self, ran_for: Duration) -> Duration {
        if ran_for >= HEALTHY_RUN {
            self.reset();
        }
        let delay = self.next;
        self.next = delay.saturating_mul(2).min(MAXIMUM_DELAY);
        delay
    }
    fn reset(&mut self) {
        *self = Self::default();
    }
}

enum Wake {
    Cancelled,
    /// The environment channel is gone, so the server is shutting down.
    Closed,
    DelayElapsed,
    Environment {
        relevant: bool,
    },
}

/// Everything needed to keep one source running.
pub(crate) struct Supervision {
    pub spec: EventSourceSpec,
    pub rules: Vec<EventRule>,
    pub dispatcher: Arc<dyn EventDispatcher>,
    pub cancel: CancellationToken,
    pub updates: watch::Receiver<Environment>,
    pub build: Build,
}

impl Supervision {
    fn sensitive(&self) -> bool {
        matches!(
            self.spec,
            EventSourceSpec::Telegram { .. }
                | EventSourceSpec::Slack { .. }
                | EventSourceSpec::Discord { .. }
                | EventSourceSpec::Matrix { .. }
                | EventSourceSpec::Webhooky { .. }
        )
    }

    fn webhooky(&self) -> bool {
        matches!(self.spec, EventSourceSpec::Webhooky { .. })
    }

    /// Wait for `delay` to pass (forever when `None`) or for an environment
    /// update that should restart the source. Webhooky ignores updates that do
    /// not touch its granted names.
    async fn wait_for_restart(
        &mut self,
        previous: &mut Environment,
        delay: Option<Duration>,
    ) -> Wake {
        let deadline = delay.map(|delay| Instant::now() + delay);
        let timer = async move {
            match deadline {
                Some(deadline) => tokio::time::sleep_until(deadline).await,
                None => std::future::pending().await,
            }
        };
        tokio::pin!(timer);
        loop {
            tokio::select! {
                () = self.cancel.cancelled() => return Wake::Cancelled,
                changed = self.updates.changed() => {
                    if changed.is_err() {
                        return Wake::Closed;
                    }
                    let values = self.updates.borrow_and_update().clone();
                    let relevant =
                        environment_affects(&self.spec, previous.as_deref(), values.as_deref());
                    *previous = values;
                    if relevant || !self.webhooky() {
                        return Wake::Environment { relevant };
                    }
                }
                () = &mut timer => return Wake::DelayElapsed,
            }
        }
    }

    /// Run `source` until it finishes, is cancelled, or fails permanently.
    pub(crate) async fn run(
        mut self,
        source: Arc<dyn EventSource>,
        initial: Environment,
    ) -> Result<(), String> {
        let sensitive = self.sensitive();
        // Only the first run uses the prebuilt source; every restart rebuilds so
        // it sees the latest environment.
        let mut prebuilt = Some(source);
        let mut previous = initial;
        let mut backoff = RestartBackoff::default();
        loop {
            let current = match prebuilt.take() {
                Some(current) => current,
                None => match (self.build)(previous.clone()) {
                    Ok(built) => built,
                    // Filesystem trouble can clear; invalid configuration cannot.
                    Err(error @ (EventError::Filesystem(_) | EventError::Io(_))) => {
                        let delay = backoff.delay_after_failure(Duration::ZERO);
                        eprintln!(
                            "event source {} unavailable: {error}; retrying in {delay:?}",
                            self.spec.id()
                        );
                        match self.wait_for_restart(&mut previous, Some(delay)).await {
                            Wake::Cancelled => return Ok(()),
                            Wake::Closed => return Err(error.to_string()),
                            Wake::Environment { relevant: true } => backoff.reset(),
                            Wake::Environment { relevant: false } | Wake::DelayElapsed => {}
                        }
                        continue;
                    }
                    Err(error) => return Err(error.to_string()),
                },
            };
            let child = self.cancel.child_token();
            let started = Instant::now();
            let run = current.run(self.rules.clone(), self.dispatcher.clone(), child.clone());
            tokio::pin!(run);
            tokio::select! {
                result = &mut run => {
                    let Err(error) = result else { return Ok(()) };
                    if !sensitive {
                        return Err(error.to_string());
                    }
                    let delay = (!self.webhooky())
                        .then(|| backoff.delay_after_failure(started.elapsed()));
                    match delay {
                        Some(delay) => eprintln!(
                            "event source {} failed: {error}; restarting in {delay:?}",
                            self.spec.id()
                        ),
                        None => eprintln!(
                            "event source {} refused: {error}; waiting for a runtime environment change",
                            self.spec.id()
                        ),
                    }
                    match self.wait_for_restart(&mut previous, delay).await {
                        Wake::Cancelled => return Ok(()),
                        Wake::Closed => return Err(error.to_string()),
                        Wake::Environment { relevant: true } => backoff.reset(),
                        Wake::Environment { relevant: false } | Wake::DelayElapsed => {}
                    }
                }
                () = self.cancel.cancelled() => {
                    child.cancel();
                    let _ = run.await;
                    return Ok(());
                }
                changed = relevant_change(&self.spec, &mut self.updates, &mut previous), if sensitive => {
                    if !changed {
                        return run.await.map_err(|error| error.to_string());
                    }
                    child.cancel();
                    let _ = run.await;
                    backoff.reset();
                }
            }
        }
    }
}

/// Resolve to `true` on a change that affects the running source, or `false`
/// once the environment channel closes.
async fn relevant_change(
    spec: &EventSourceSpec,
    updates: &mut watch::Receiver<Environment>,
    previous: &mut Environment,
) -> bool {
    while updates.changed().await.is_ok() {
        let values = updates.borrow_and_update().clone();
        let relevant = environment_affects(spec, previous.as_deref(), values.as_deref());
        *previous = values;
        if relevant {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests;
