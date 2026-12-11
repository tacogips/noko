#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args
        .last()
        .is_some_and(|arg| matches!(arg.as_str(), "-h" | "--help" | "help"))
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
            "Usage: noko-meta-marketing-trusted-head-broker --state-dir PATH --socket PATH --writer-uid UID\n\nCommands: "
        );
        return;
    }
    if args == ["--version"] || args == ["-V"] {
        println!("{}", include_str!("../../../VERSION").trim());
        return;
    }
    std::process::exit(noko_plugin_meta_cli_broker::run(args).await);
}
