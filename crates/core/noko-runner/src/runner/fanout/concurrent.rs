//! Bounded polling of child runs, with fail-fast cancellation.
use super::super::execution::SequentialRunError;
use noko_session::{FailureKind, LocalFanoutBranch, SessionSnapshot, SessionStatus};
use noko_workflow::fanout::FanoutFailurePolicy;
use std::{
    future::{Future, poll_fn},
    pin::Pin,
    task::Poll,
};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;

type Task<'a> = Pin<
    Box<
        dyn Future<Output = Result<(&'a LocalFanoutBranch, SessionSnapshot), SequentialRunError>>
            + Send
            + 'a,
    >,
>;

/// Infrastructure errors cancel all sibling tasks regardless of failure policy;
/// the tasks are drained before the first infrastructure error is returned.
pub(crate) async fn execute<'a>(
    tasks: Vec<Task<'a>>,
    limit: usize,
    policy: FanoutFailurePolicy,
    cancel: &CancellationToken,
) -> Result<Vec<(&'a LocalFanoutBranch, SessionSnapshot)>, SequentialRunError> {
    let semaphore = Semaphore::new(limit.min(tasks.len()).max(1));
    let mut tasks: Vec<_> = tasks
        .into_iter()
        .map(|task| {
            let semaphore = &semaphore;
            Box::pin(async move {
                let _permit = semaphore.acquire().await.map_err(|_| {
                    SequentialRunError::Publication("fanout semaphore closed".into())
                })?;
                task.await
            })
        })
        .collect();
    let mut results = Vec::with_capacity(tasks.len());
    let mut first_error = None;
    poll_fn(|cx| {
        let mut index = 0;
        while index < tasks.len() {
            match tasks[index].as_mut().poll(cx) {
                Poll::Pending => index += 1,
                Poll::Ready(result) => {
                    // Keep branch order: when a settled branch returns, the
                    // freed slot goes to the next one, not to the last one.
                    drop(tasks.remove(index));
                    let (branch, child) = match result {
                        Ok(result) => result,
                        Err(error) => {
                            cancel.cancel();
                            if first_error.is_none() {
                                first_error = Some(error);
                            }
                            continue;
                        }
                    };
                    if policy == FanoutFailurePolicy::FailFast
                        && (child.status == SessionStatus::Cancelled
                            || (child.status == SessionStatus::Failed
                                && child.failure_kind != Some(FailureKind::MaxStepsExceeded)))
                    {
                        cancel.cancel();
                    }
                    results.push((branch, child));
                }
            }
        }
        if tasks.is_empty() {
            if let Some(error) = first_error.take() {
                Poll::Ready(Err(error))
            } else {
                Poll::Ready(Ok(std::mem::take(&mut results)))
            }
        } else {
            Poll::Pending
        }
    })
    .await
}
