#![forbid(unsafe_code)]

mod reader_command;

#[cfg(not(test))]
use {noko_cliargs as _, noko_plugin_gmail_read as _, noko_retry as _};

#[cfg(not(test))]
#[tokio::main]
async fn main() -> std::process::ExitCode {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let env = std::env::vars().collect();
    if let [command, action, flag, id] = args.as_slice()
        && command == "message"
        && action == "get"
        && flag == "--id"
    {
        if noko_plugin_gmail_core::message::message_url(id).is_err() {
            eprintln!("invalid message ID");
            return std::process::ExitCode::from(2);
        }
        let cancel = tokio_util::sync::CancellationToken::new();
        let Ok(token) = noko_plugin_gmail_cli::token::token(
            &env,
            noko_plugin_gmail_core::GmailMode::Reader,
            cancel.clone(),
        )
        .await
        else {
            eprintln!("Gmail authentication required");
            return std::process::ExitCode::from(3);
        };
        let client = noko_plugin_gmail_core::client::GmailHttpClient::new(
            std::time::Duration::from_secs(30),
        );
        return match reader_command::execute(&args, &token, &client, &cancel).await {
            Ok(output) => {
                println!("{output}");
                std::process::ExitCode::SUCCESS
            }
            Err(error) => {
                if matches!(
                    error,
                    noko_plugin_gmail_core::message::MessageError::Redaction(_)
                ) {
                    return std::process::ExitCode::from(2);
                }
                eprintln!("{error}");
                std::process::ExitCode::from(
                    if matches!(
                        error,
                        noko_plugin_gmail_core::message::MessageError::AuthRequired
                    ) {
                        3
                    } else {
                        6
                    },
                )
            }
        };
    }
    let (status, output) = noko_plugin_gmail_cli::run(
        noko_plugin_gmail_core::GmailMode::Reader,
        &args,
        &env,
        |resolvers, context| {
            let _ = (resolvers, context);
        },
    )
    .await;
    if status == 0 {
        println!("{output}");
    } else {
        eprintln!("{output}");
    }
    std::process::ExitCode::from(status)
}

#[cfg(test)]
#[tokio::main]
pub(crate) async fn main() -> std::process::ExitCode {
    let args = (1..=4)
        .map(|i| std::env::var(format!("NOKO_TEST_ARG_{i}")).expect("fixture argument"))
        .collect::<Vec<_>>();
    let token = std::env::var("NOKO_GMAIL_ACCESS_TOKEN").expect("fixture token");
    let cancel = tokio_util::sync::CancellationToken::new();
    match reader_command::execute(&args, &token, &crate::test_client(), &cancel).await {
        Ok(output) => {
            println!("{output}");
            std::process::ExitCode::SUCCESS
        }
        Err(error) => {
            if matches!(
                error,
                noko_plugin_gmail_core::message::MessageError::Redaction(_)
            ) {
                return std::process::ExitCode::from(2);
            }
            eprintln!("{error}");
            std::process::ExitCode::from(
                if matches!(
                    error,
                    noko_plugin_gmail_core::message::MessageError::AuthRequired
                ) {
                    3
                } else {
                    6
                },
            )
        }
    }
}

#[cfg(test)]
#[allow(dead_code)]
fn test_client() -> noko_plugin_gmail_core::client::GmailHttpClient {
    panic!("fixture provided by Gmail core tests")
}
