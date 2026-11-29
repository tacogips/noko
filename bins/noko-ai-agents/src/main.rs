use noko_ai_agents::cli::CliIo;
use std::process::ExitCode;
use tokio_util::sync::CancellationToken;

#[tokio::main]
async fn main() -> ExitCode {
    let env = std::env::vars().collect();
    let args = std::env::args().skip(1).collect();
    let cancel = CancellationToken::new();
    let signal_cancel = cancel.clone();
    let signal_task = tokio::spawn(async move {
        #[cfg(unix)]
        {
            use tokio::signal::unix::{SignalKind, signal};
            if let (Ok(mut interrupt), Ok(mut terminate), Ok(mut hangup)) = (
                signal(SignalKind::interrupt()),
                signal(SignalKind::terminate()),
                signal(SignalKind::hangup()),
            ) {
                tokio::select! {
                    _ = interrupt.recv() => {},
                    _ = terminate.recv() => {},
                    _ = hangup.recv() => {},
                    _ = tokio::signal::ctrl_c() => {},
                }
                signal_cancel.cancel();
                return;
            }
        }
        let _ = tokio::signal::ctrl_c().await;
        signal_cancel.cancel();
    });
    let code = noko_ai_agents::cli::run(
        args,
        env,
        CliIo {
            stdin: Box::new(tokio::io::stdin()),
            stdout: Box::new(tokio::io::stdout()),
            stderr: Box::new(tokio::io::stderr()),
        },
        cancel,
    )
    .await;
    signal_task.abort();
    ExitCode::from(code as u8)
}
