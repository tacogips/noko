#![forbid(unsafe_code)]

mod auth;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    let result = noko_plugin_gservice_cli::run_with_env(
        &args,
        &env,
        noko_plugin_gservice_cli::Tier::Auth,
        &auth::AuthHandler {
            browser: noko_oauth::PlatformBrowserOpener {
                spawner: noko_oauth::TokioProcessSpawner,
                clock: Box::new(noko_clock::SystemClock),
            },
            transport: std::sync::Arc::new(noko_oauth::HttpxOAuthTransport::new()),
            token_url: "https://oauth2.googleapis.com/token".into(),
            revoke_url: "https://oauth2.googleapis.com/revoke".into(),
        },
    )
    .await;
    print!("{}", String::from_utf8_lossy(&result.stdout));
    eprint!("{}", String::from_utf8_lossy(&result.stderr));
    if result.exit_code != 0 {
        std::process::exit(result.exit_code);
    }
}
