#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let env = std::env::vars().collect();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.as_slice() == ["--version"] {
        println!("noko-tiktok-business-writer {}", env!("CARGO_PKG_VERSION"));
        return;
    }
    let executor = noko_plugin_tiktok_core::http::TikTokExecutor::live();
    match noko_plugin_tiktok_cli_writer::run_with_executor(&args, &env, &executor).await {
        Ok(result) => println!("{result}"),
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(error.exit_code());
        }
    }
}
