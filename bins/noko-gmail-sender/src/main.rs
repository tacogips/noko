#![forbid(unsafe_code)]

#[tokio::main]
async fn main() -> std::process::ExitCode {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let env = std::env::vars().collect();
    let (status, output) = noko_plugin_gmail_cli::run(
        noko_plugin_gmail_core::GmailMode::Sender,
        &args,
        &env,
        |resolvers, context| {
            noko_plugin_gmail_draft::register_draft_resolvers(resolvers, context.clone());
            noko_plugin_gmail_send::register_send_resolvers(resolvers, context.clone());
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
