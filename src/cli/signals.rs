//! Process cancellation and bounded shutdown.
use super::exit::ExitStatus;
use std::{future::Future, time::Duration};
use tokio_util::sync::CancellationToken;
pub(crate) async fn run<F: Future<Output = ExitStatus>>(
    future: F,
    cancel: CancellationToken,
) -> ExitStatus {
    run_with_signal_status(future, cancel, ExitStatus::Failure).await
}

pub(crate) async fn run_serve<F: Future<Output = ExitStatus>>(
    future: F,
    cancel: CancellationToken,
) -> ExitStatus {
    tokio::pin!(future);
    tokio::select! {
        status = &mut future => status,
        () = signal() => {
            cancel.cancel();
            tokio::time::timeout(Duration::from_secs(5), &mut future).await.unwrap_or(ExitStatus::Failure)
        }
    }
}

pub(crate) async fn run_hidden<F: Future<Output = ExitStatus>>(
    future: F,
    cancel: CancellationToken,
) -> ExitStatus {
    run_with_signal_status(future, cancel, ExitStatus::child(130)).await
}

pub(crate) async fn run_send<F: Future<Output = ExitStatus>>(
    future: F,
    cancel: CancellationToken,
) -> ExitStatus {
    tokio::pin!(future);
    tokio::select! {
        biased;
        () = signal() => {
            cancel.cancel();
            let _ = tokio::time::timeout(Duration::from_secs(12), &mut future).await;
            ExitStatus::Failure
        }
        status = &mut future => status,
    }
}

async fn run_with_signal_status<F: Future<Output = ExitStatus>>(
    future: F,
    cancel: CancellationToken,
    signal_status: ExitStatus,
) -> ExitStatus {
    tokio::pin!(future);
    tokio::select! {
        biased;
        () = signal() => { cancel.cancel(); let _ = tokio::time::timeout(Duration::from_secs(5), &mut future).await; signal_status }
        status = &mut future => status,
    }
}
#[cfg(unix)]
async fn signal() {
    use tokio::signal::unix::{SignalKind, signal};
    match (
        signal(SignalKind::interrupt()),
        signal(SignalKind::terminate()),
    ) {
        (Ok(mut interrupt), Ok(mut terminate)) => {
            tokio::select! { _ = interrupt.recv() => {}, _ = terminate.recv() => {} }
        }
        _ => {
            let _ = tokio::signal::ctrl_c().await;
        }
    }
}
#[cfg(not(unix))]
async fn signal() {
    let _ = tokio::signal::ctrl_c().await;
}
