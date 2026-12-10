#![forbid(unsafe_code)]

use noko_plugin_anydoc_cli::{Context, run};
use std::io::Read;

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut input = String::new();
    if args.len() == 1
        && args.first().is_some_and(|arg| arg == "workflow-convert")
        && let Err(error) = std::io::stdin().read_to_string(&mut input)
    {
        eprintln!("{error}");
        std::process::exit(1);
    }
    let context = Context {
        working_directory: std::env::current_dir().unwrap_or_default(),
        temporary_directory: std::env::temp_dir(),
        operator_bin: std::env::var("NOKO_ANYDOC_BIN").ok(),
        plugin_mode: std::env::var_os("NOKO_PLUGIN_ID").is_some(),
        input,
    };
    let outcome = run(&args, &context).await;
    if outcome.code == 0 {
        println!("{}", outcome.output);
    } else {
        eprintln!("{}", outcome.output);
    }
    std::process::exit(outcome.code);
}
