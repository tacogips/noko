#![forbid(unsafe_code)]

use noko_tool_kit::{EnvMap, Runner};
use std::io::Write;
use tokio_util::sync::CancellationToken;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env: EnvMap = std::env::vars().collect();
    let result = noko_plugin_meta_cli_deleter::Cli
        .run(CancellationToken::new(), &args, &env, None)
        .await;
    let _ = std::io::stdout().write_all(&result.stdout);
    let _ = std::io::stderr().write_all(&result.stderr);
    std::process::exit(result.exit_code);
}
