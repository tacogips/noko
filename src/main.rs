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
    runtime
        .block_on(noko::cli::main_entry(noko::composition::env::args()))
        .into()
}
