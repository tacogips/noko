//! Binary entry point.
fn main() -> std::process::ExitCode {
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("failed to start runtime: {error}");
            return std::process::ExitCode::FAILURE;
        }
    };
    let status = runtime.block_on(noko::cli::main_entry(noko::composition::env::args()));
    // Blocking host tasks cannot be forcibly aborted by Tokio. Bound runtime
    // shutdown after the command has already requested their cancellation.
    runtime.shutdown_timeout(std::time::Duration::from_secs(1));
    status.into()
}
