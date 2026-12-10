#![forbid(unsafe_code)]
mod write_ops;
pub fn dispatch(
    args: &[String],
    ctx: &noko_plugin_pdf_cli::Context,
) -> noko_plugin_pdf_cli::Response {
    noko_plugin_pdf_cli::dispatch(
        noko_plugin_pdf_cli::Role::Full,
        args,
        ctx,
        Some(&write_ops::FullWriteOps),
    )
}
pub fn run_worker(stdin: &[u8]) -> (Vec<u8>, u8) {
    noko_plugin_pdf_cli::run_worker(stdin, Some(&write_ops::FullWriteOps))
}
