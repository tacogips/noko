#![forbid(unsafe_code)]

#[path = "../../noko-google-docs-reader/src/read_handler.rs"]
mod read_handler;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    let response = noko_plugin_gdocs_cli::run_with_env(
        noko_plugin_gdocs_core::DocProduct::Sheets,
        noko_plugin_gdocs_core::DocRole::Reader,
        &args,
        &env,
        &read_handler::Reader,
    )
    .await;
    if response.exit_code == 2
        && [
            "REDACTION_FAILURE",
            "Unable to safely render output",
            "!",
            "?",
        ]
        .contains(&response.output.as_str())
    {
        eprintln!("{}", response.output);
    } else {
        println!("{}", response.output);
    }
    std::process::exit(response.exit_code);
}
