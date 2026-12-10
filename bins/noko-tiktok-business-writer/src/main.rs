#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let env = std::env::vars().collect();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args
        .last()
        .is_some_and(|arg| matches!(arg.as_str(), "-h" | "--help" | "help"))
        && (args.len() < 2 || !args[args.len() - 2].starts_with("--"))
    {
        if args.len() > 1 {
            let command = args[..args.len() - 1]
                .iter()
                .take_while(|arg| !arg.starts_with('-'))
                .cloned()
                .collect::<Vec<_>>()
                .join(" ");
            if !command.is_empty() {
                println!("Usage: {} {command} [OPTIONS]", env!("CARGO_PKG_NAME"));
                return;
            }
        }
        println!(
            "Usage: noko-tiktok-business-writer <OPERATION> [OPTIONS]\n\nCommands: catalog show, config validate, campaigns status update, adgroups status update, ads status update"
        );
        return;
    }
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
