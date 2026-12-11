#![forbid(unsafe_code)]

fn main() -> std::process::ExitCode {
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
                return std::process::ExitCode::SUCCESS;
            }
        }
        println!(
            "Usage: noko-meta-marketing-writer <COMMAND> [OPTIONS]\n\nCommands: graph post, plan apply, plan reconcile"
        );
        return std::process::ExitCode::SUCCESS;
    }
    if args == ["--version"] || args == ["-V"] {
        println!("{}", include_str!("../../../VERSION").trim());
        return std::process::ExitCode::SUCCESS;
    }
    let result = noko_plugin_meta_cli_writer::run_with_token(&args, || {
        std::env::var("META_ACCESS_TOKEN").ok()
    });
    eprintln!("{}", result.message);
    std::process::ExitCode::from(result.exit_code)
}
