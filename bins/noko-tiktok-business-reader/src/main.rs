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
            "Usage: noko-tiktok-business-reader <OPERATION> [OPTIONS]\n\nCommands: catalog show, config validate, advertisers list, advertisers get, campaigns list, adgroups list, ads list, reports integrated"
        );
        return;
    }
    if is_version(&args) {
        println!("noko-tiktok-business-reader {}", env!("CARGO_PKG_VERSION"));
        return;
    }
    #[cfg(feature = "mock-provider")]
    let executor = match std::env::var("NOKO_TIKTOK_MOCK_ORIGIN") {
        Ok(origin) => {
            match noko_plugin_tiktok_core::http::TikTokExecutor::loopback_for_testing(&origin) {
                Ok(executor) => executor,
                Err(_) => {
                    eprintln!("invalid mock origin");
                    std::process::exit(2);
                }
            }
        }
        Err(_) => noko_plugin_tiktok_core::http::TikTokExecutor::live(),
    };
    #[cfg(not(feature = "mock-provider"))]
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

fn is_version(args: &[String]) -> bool {
    matches!(args, [flag] if flag == "--version" || flag == "-V")
}

#[cfg(test)]
mod version_tests {
    #[test]
    fn short_and_long_version_use_same_output_path() {
        assert!(super::is_version(&["-V".into()]));
        assert!(super::is_version(&["--version".into()]));
        assert!(!super::is_version(&["version".into()]));
    }
}
