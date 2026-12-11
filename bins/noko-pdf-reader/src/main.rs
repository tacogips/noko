#![forbid(unsafe_code)]

fn main() -> std::process::ExitCode {
    noko_plugin_pdf_cli::run_process(dispatch, run_worker, || {
        std::env::var_os("NOKO_PLUGIN_ID").is_some()
    })
}

fn dispatch(args: &[String], ctx: &noko_plugin_pdf_cli::Context) -> noko_plugin_pdf_cli::Response {
    noko_plugin_pdf_cli::dispatch(noko_plugin_pdf_cli::Role::Reader, args, ctx, None)
}

fn run_worker(stdin: &[u8]) -> (Vec<u8>, u8) {
    noko_plugin_pdf_cli::run_worker(stdin, None)
}
