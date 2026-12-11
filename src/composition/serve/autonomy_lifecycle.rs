//! Owned lifecycle for a reconciled autonomous topic.
use std::time::Duration;

use noko_orchestrator::{
    discovery::{DiscoveryCoordinator, DiscoveryError},
    task_pool::{AutonomousTaskScheduler, SchedulerError},
};
use noko_tasks::{TaskStore, TopicId};
use tokio_util::sync::CancellationToken;

use super::{AutonomyRuntime, StartedAutonomyRuntime};

/// Owns a topic's background loops. Shutdown waits for in-flight work.
pub struct AutonomyHandle {
    cancel: CancellationToken,
    task: Option<tokio::task::JoinHandle<Result<(), String>>>,
}

impl AutonomyHandle {
    /// Request shutdown and wait until every loop has exited.
    pub async fn shutdown(mut self) -> Result<(), String> {
        self.cancel.cancel();
        self.task
            .take()
            .ok_or("autonomy task missing")?
            .await
            .map_err(|e| e.to_string())?
    }
}

impl Drop for AutonomyHandle {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

async fn run_until_serve_or_failure<F>(
    handles: Vec<AutonomyHandle>,
    runtime_cancel: CancellationToken,
    serve: F,
) -> Result<(), String>
where
    F: std::future::Future<Output = Result<(), String>>,
{
    let mut workers = tokio::task::JoinSet::new();
    for mut handle in handles {
        workers.spawn(async move {
            let task = handle.task.take().ok_or("autonomy task missing")?;
            let result = task.await.map_err(|e| e.to_string())?;
            drop(handle);
            result
        });
    }
    tokio::pin!(serve);
    let result = if workers.is_empty() {
        serve.await
    } else {
        tokio::select! {
            result = &mut serve => result,
            result = workers.join_next() => match result {
                Some(Ok(Err(error))) => Err(error),
                Some(Err(error)) => Err(error.to_string()),
                _ => Err("autonomy runtime exited unexpectedly".into()),
            },
        }
    };
    runtime_cancel.cancel();
    let mut shutdown_error = None;
    while let Some(result) = workers.join_next().await {
        match result {
            Ok(Ok(())) => {}
            Ok(Err(error)) => {
                shutdown_error.get_or_insert(error);
            }
            Err(error) => {
                shutdown_error.get_or_insert(error.to_string());
            }
        }
    }
    result.and_then(|()| shutdown_error.map_or(Ok(()), Err))
}

impl AutonomyRuntime {
    /// Run a serve lifecycle after all supplied topics have recovered, then join their loops.
    pub async fn run_managed<F>(
        runtimes: Vec<(Self, TopicId)>,
        interval: Duration,
        cancel: CancellationToken,
        serve: F,
    ) -> Result<(), String>
    where
        F: std::future::Future<Output = Result<(), String>>,
    {
        let runtime_cancel = cancel.child_token();
        let handles = Self::start_many_managed(runtimes, interval, runtime_cancel.clone()).await?;
        run_until_serve_or_failure(handles, runtime_cancel, serve).await
    }

    /// Reconcile and recover before starting any topic loop.
    pub async fn start_managed(
        self,
        topic: TopicId,
        interval: Duration,
        parent_cancel: CancellationToken,
    ) -> Result<AutonomyHandle, String> {
        if interval.is_zero() {
            return Err("autonomy loop interval must be positive".into());
        }
        let started = self.startup(&topic).await?;
        Ok(started.start_loops(topic, interval, parent_cancel))
    }

    /// Recover every topic before permitting any of their loops to dispatch work.
    pub async fn start_many_managed(
        runtimes: Vec<(Self, TopicId)>,
        interval: Duration,
        parent_cancel: CancellationToken,
    ) -> Result<Vec<AutonomyHandle>, String> {
        if interval.is_zero() {
            return Err("autonomy loop interval must be positive".into());
        }
        if let Some((first, _)) = runtimes.first()
            && runtimes
                .iter()
                .any(|(runtime, _)| !first.budget.shares_authority_with(&runtime.budget))
        {
            return Err("autonomy runtimes must share one budget and kill switch".into());
        }
        let mut recovered = Vec::with_capacity(runtimes.len());
        for (runtime, topic) in runtimes {
            let started = runtime.startup(&topic).await.inspect_err(|_| {
                eprintln!(
                    "autonomy startup recovery failed for topic {topic}; no topics will start"
                );
            })?;
            recovered.push((started, topic));
        }
        Ok(recovered
            .into_iter()
            .map(|(runtime, topic)| runtime.start_loops(topic, interval, parent_cancel.clone()))
            .collect())
    }
}

impl StartedAutonomyRuntime {
    fn start_loops(
        self,
        topic: TopicId,
        interval: Duration,
        parent_cancel: CancellationToken,
    ) -> AutonomyHandle {
        let AutonomyRuntime {
            scheduler,
            merge,
            discovery,
            tasks,
            budget: _,
            topic: _,
            clock,
            outbox,
        } = self.0;
        let cancel = parent_cancel.child_token();
        let worker_cancel = cancel.clone();
        let task = tokio::spawn(async move {
            let mut workers = tokio::task::JoinSet::new();
            if let Some(outbox) = outbox {
                let reaper_cancel = worker_cancel.clone();
                let reaper_scheduler = scheduler.clone();
                let reaper_topic = topic.clone();
                workers.spawn(async move {
                    loop {
                        tokio::select! {
                            _ = reaper_cancel.cancelled() => return Ok::<(), String>(()),
                            _ = tokio::time::sleep(interval) => {}
                        }
                        let cutoff = clock.now().timestamp_millis();
                        drain_and_reap(
                            outbox.clone(),
                            reaper_scheduler.clone(),
                            reaper_topic.clone(),
                            cutoff,
                        )
                        .await?;
                    }
                });
            }
            let scheduler_topic = topic.clone();
            let scheduler_cancel = worker_cancel.clone();
            workers.spawn(async move {
                loop {
                    tokio::select! {
                        _ = scheduler_cancel.cancelled() => return Ok::<(), String>(()),
                        _ = tokio::time::sleep(interval) => {}
                    }
                    let outcome = scheduler
                        .on_queue_event(&scheduler_topic)
                        .await
                        .map_err(|e| e.to_string())?;
                    for failure in outcome.errors {
                        if failure.release_error.is_some()
                            || !retryable_scheduler_error(&failure.error)
                        {
                            return Err(failure.error.to_string());
                        }
                        eprintln!("autonomy dispatch failed; will retry on the next queue event");
                    }
                }
            });
            let discovery_topic = topic.clone();
            let discovery_cancel = worker_cancel.clone();
            workers.spawn(async move {
                loop {
                    tokio::select! {
                        _ = discovery_cancel.cancelled() => return Ok::<(), String>(()),
                        _ = tokio::time::sleep(interval) => {}
                    }
                    for periodic in [false, true] {
                        let result = if periodic {
                            discovery.run_periodic_sweep(&discovery_topic).await
                        } else {
                            discovery.run_if_drained(&discovery_topic).await
                        };
                        if let Err(error) = result {
                            if !retryable_discovery_error(&error) {
                                return Err(error.to_string());
                            }
                            eprintln!(
                                "autonomy discovery host failed; will retry on the next interval"
                            );
                        }
                    }
                }
            });
            let merge_cancel = worker_cancel.clone();
            workers.spawn(async move {
                loop {
                    tokio::select! {
                        _ = merge_cancel.cancelled() => return Ok::<(), String>(()),
                        _ = tokio::time::sleep(interval) => {}
                    }
                    let tasks = tasks.clone();
                    let merge = merge.clone();
                    let topic = topic.clone();
                    tokio::task::spawn_blocking(move || {
                        if let Some(intent) =
                            tasks.get_merge_intent(&topic).map_err(|e| e.to_string())?
                        {
                            merge.commit_merge(&intent).map_err(|e| e.to_string())?;
                        }
                        Ok::<(), String>(())
                    })
                    .await
                    .map_err(|e| e.to_string())??;
                }
            });
            let mut failure = None;
            while let Some(result) = workers.join_next().await {
                match result {
                    Ok(Ok(())) => {}
                    Ok(Err(error)) => {
                        failure.get_or_insert(error);
                        worker_cancel.cancel();
                    }
                    Err(error) => {
                        failure.get_or_insert(error.to_string());
                        worker_cancel.cancel();
                    }
                }
            }
            failure.map_or(Ok(()), Err)
        });
        AutonomyHandle {
            cancel,
            task: Some(task),
        }
    }
}

/// Deliver queued completions before fencing and reaping expired attempts.
pub async fn drain_and_reap(
    outbox: std::sync::Arc<noko_tasks::TopicOutbox<super::AutonomyCompletion>>,
    scheduler: std::sync::Arc<noko_orchestrator::task_pool::PullTaskScheduler>,
    topic: TopicId,
    cutoff: i64,
) -> Result<(), String> {
    let runtime = tokio::runtime::Handle::current();
    tokio::task::spawn_blocking(move || {
        let token = outbox
            .drain_fenced(cutoff, |message| {
                let drone = message.drone.parse().map_err(|error| {
                    noko_tasks::TaskError::InvalidInput(format!(
                        "invalid completion drone: {error}"
                    ))
                })?;
                runtime
                    .block_on(scheduler.submit_for_review(
                        &message.task,
                        &drone,
                        message.epoch,
                        &message.head_sha,
                        &message.bundle,
                    ))
                    .map_err(|error| noko_tasks::TaskError::InvalidInput(error.to_string()))
            })
            .map_err(|error| error.to_string())?;
        if let Some(token) = token {
            runtime
                .block_on(scheduler.reap_expired(&topic, token))
                .map_err(|error| error.to_string())?;
        }
        Ok(())
    })
    .await
    .map_err(|error| error.to_string())?
}

fn retryable_scheduler_error(error: &SchedulerError) -> bool {
    matches!(error, SchedulerError::Rejected(_))
}

fn retryable_discovery_error(error: &DiscoveryError) -> bool {
    matches!(error, DiscoveryError::Host(_))
}

#[cfg(test)]
mod tests {
    use super::{
        AutonomyHandle, CancellationToken, DiscoveryError, SchedulerError,
        retryable_discovery_error, retryable_scheduler_error, run_until_serve_or_failure,
    };

    #[tokio::test]
    async fn fatal_loop_stops_serve_and_cancels_other_loops() {
        let cancel = CancellationToken::new();
        let first_cancel = cancel.child_token();
        let second_cancel = cancel.child_token();
        let observed = second_cancel.clone();
        let failed = AutonomyHandle {
            cancel: first_cancel,
            task: Some(tokio::spawn(async { Err("fatal loop".to_owned()) })),
        };
        let waiting = AutonomyHandle {
            cancel: second_cancel,
            task: Some(tokio::spawn(async move {
                observed.cancelled().await;
                Ok(())
            })),
        };
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            run_until_serve_or_failure(vec![failed, waiting], cancel, std::future::pending()),
        )
        .await
        .unwrap();
        assert_eq!(result, Err("fatal loop".to_owned()));
    }

    #[tokio::test]
    async fn runtime_stays_alive_until_serve_finishes() {
        let cancel = CancellationToken::new();
        let child = cancel.child_token();
        let observed = child.clone();
        let (started, ready) = tokio::sync::oneshot::channel();
        let handle = AutonomyHandle {
            cancel: child,
            task: Some(tokio::spawn(async move {
                let _ = started.send(());
                observed.cancelled().await;
                Ok(())
            })),
        };
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            run_until_serve_or_failure(vec![handle], cancel, async move {
                ready.await.map_err(|e| e.to_string())?;
                Ok(())
            }),
        )
        .await
        .unwrap();
        assert!(result.is_ok());
    }

    #[test]
    fn transient_dispatch_errors_are_retryable_but_invalid_configuration_is_fatal() {
        assert!(retryable_scheduler_error(&SchedulerError::Rejected(
            "busy".into()
        )));
        assert!(!retryable_scheduler_error(&SchedulerError::Host(
            "unavailable".into()
        )));
        assert!(!retryable_scheduler_error(&SchedulerError::InvalidConfig(
            "bad topic"
        )));
    }

    #[test]
    fn discovery_host_errors_are_retryable_but_invalid_configuration_is_fatal() {
        assert!(retryable_discovery_error(&DiscoveryError::Host(
            "unavailable".into()
        )));
        assert!(!retryable_discovery_error(&DiscoveryError::Invalid(
            "bad topic"
        )));
        assert!(!retryable_discovery_error(&DiscoveryError::Poisoned));
    }
}
