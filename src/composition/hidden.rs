//! Hidden worker entry points.
mod private;

use crate::{cli::exit::ExitStatus, composition::env};
use noko_sandbox::worker::{WorkerGuestHome, serve_node_worker};
use std::io::Read;
use tokio_util::sync::CancellationToken;

async fn read_stdin(cancel: &CancellationToken) -> Result<Vec<u8>, ()> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = std::io::stdin()
            .lock()
            .take(64 * 1024 * 1024 + 2)
            .read_to_end(&mut bytes);
        let _ = tx.send(result.map(|_| bytes));
    });
    tokio::select! {
        _ = cancel.cancelled() => Err(()),
        result = rx => result.map_err(|_| ())?.map_err(|_| ()),
    }
}

pub(crate) async fn run(word: &str, cancel: CancellationToken) -> ExitStatus {
    let ctx = match env::capture() {
        Ok(ctx) => ctx,
        Err(_) => {
            return if word == "__noko-node-worker" {
                ExitStatus::child(112)
            } else {
                ExitStatus::Failure
            };
        }
    };
    // The opt-in diagnostic lets a supervisor wait until signal handling is
    // installed before signalling a worker that is blocked reading input.
    if ctx
        .env
        .get("NOKO_WORKER_READY_NOTIFY")
        .is_some_and(|v| v == "1")
    {
        eprintln!("noko worker ready");
    }
    match word {
        "__noko-node-worker" => {
            let guest = match WorkerGuestHome::verify(&ctx.home, &ctx.env) {
                Ok(guest) => guest,
                Err(error) => return ExitStatus::child(error.exit_code()),
            };
            let input = match read_stdin(&cancel).await {
                Ok(input) => input,
                Err(()) => return ExitStatus::child(130),
            };
            let result = serve_node_worker(
                &guest,
                std::io::Cursor::new(input),
                std::io::stdout().lock(),
                cancel,
                async |request, cancel| {
                    noko_adapter::worker_exec::execute_worker_request(request, cancel, &ctx.home)
                        .await
                },
                noko_adapter::worker_exec::validate_private_output,
            )
            .await;
            result.map_or_else(
                |error| ExitStatus::child(error.exit_code()),
                |()| ExitStatus::Success,
            )
        }
        "__noko-private-workflow-worker" => private::run(&ctx, cancel).await,
        _ => ExitStatus::Usage,
    }
}
