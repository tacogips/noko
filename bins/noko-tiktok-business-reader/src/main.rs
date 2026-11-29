#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let env = std::env::vars().collect();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.as_slice() == ["--version"] {
        println!("noko-tiktok-business-reader {}", env!("CARGO_PKG_VERSION"));
        return;
    }
    let executor = noko_plugin_tiktok_core::http::TikTokExecutor::live();
    match noko_plugin_tiktok_cli_reader::run_with_deps(
        &args,
        &env,
        &noko_clock::SystemClock,
        &executor,
    )
    .await
    {
        Ok(result) => println!("{result}"),
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(error.exit_code());
        }
    }
}
