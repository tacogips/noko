#![forbid(unsafe_code)]

fn main() -> std::process::ExitCode {
    noko_plugin_pdf_cli::run_process(
        noko_plugin_pdf_cli_full::dispatch,
        noko_plugin_pdf_cli_full::run_worker,
        || std::env::var_os("NOKO_PLUGIN_ID").is_some(),
    )
}
