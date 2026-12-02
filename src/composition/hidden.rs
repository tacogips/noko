//! Hidden worker entry points.
mod private;

use crate::{cli::exit::ExitStatus, composition::env};
use noko_sandbox::worker::{
    WorkerFailure, WorkerFailureCode, WorkerGuestHome, WorkerRecord, WorkerResponse,
    serve_node_worker,
};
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
                async |_, _| WorkerResponse {
                    events: vec![],
                    terminal: WorkerRecord::Failure {
                        failure: WorkerFailure {
                            code: WorkerFailureCode::PolicyBlocked,
                            message: "node worker backend unavailable".into(),
                            is_retryable: None,
                            retry_after_seconds: None,
                        },
                        vendor_session_id: None,
                    },
                },
                |_, _| false,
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
