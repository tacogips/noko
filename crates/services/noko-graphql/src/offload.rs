//! Run synchronous work on the blocking pool. Use completion for compensating writes.
use tokio_util::task::AbortOnDropHandle;

pub(crate) async fn offload<T: Send + 'static, E: Send + 'static>(
    on_failure: fn() -> E,
    operation: impl FnOnce() -> Result<T, E> + Send + 'static,
) -> Result<T, E> {
    let runtime = tokio::runtime::Handle::try_current().map_err(|_| on_failure())?;
    let handle = AbortOnDropHandle::new(runtime.spawn_blocking(operation));
    resolve(handle.await, on_failure)
}

pub(crate) async fn offload_to_completion<T: Send + 'static, E: Send + 'static>(
    on_failure: fn() -> E,
    operation: impl FnOnce() -> Result<T, E> + Send + 'static,
) -> Result<T, E> {
    let runtime = tokio::runtime::Handle::try_current().map_err(|_| on_failure())?;
    resolve(runtime.spawn_blocking(operation).await, on_failure)
}

fn resolve<T, E>(
    result: Result<Result<T, E>, tokio::task::JoinError>,
    on_failure: fn() -> E,
) -> Result<T, E> {
    match result {
        Ok(result) => result,
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(_) => Err(on_failure()),
    }
}

#[cfg(test)]
#[path = "offload_tests.rs"]
mod tests;
