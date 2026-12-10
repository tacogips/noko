#![forbid(unsafe_code)]

use noko_plugin_web_cli::{Command, HELP, parse_args};

fn database_path() -> Option<std::path::PathBuf> {
    std::env::var_os("WEB_GATEWAY_DB")
        .map(std::path::PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME").map(|home| {
                std::path::PathBuf::from(home).join(".local/share/web-gateway/web-gateway.sqlite3")
            })
        })
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env: std::collections::BTreeMap<String, String> = std::env::vars_os()
        .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
        .collect();
    match parse_args(&args) {
        Command::Help => print!("{HELP}"),
        Command::Version => println!("noko-web {}", env!("CARGO_PKG_VERSION")),
        Command::Unsupported => {
            if args.first().is_some_and(|arg| arg == "config") {
                match noko_plugin_web_cli::config(&args[1..], &env) {
                    Ok(output) => println!("{output}"),
                    Err(error) => {
                        eprintln!("{error}");
                        std::process::exit(2);
                    }
                }
            } else if args.first().is_some_and(|arg| arg == "collect") {
                use std::io::Read;
                if args.len() != 1 {
                    eprintln!("invalid collect arguments");
                    std::process::exit(2);
                }
                let mut input = Vec::new();
                let read = std::io::stdin()
                    .lock()
                    .take(8_000_001)
                    .read_to_end(&mut input);
                if read.is_err() {
                    eprintln!("cannot read collection input");
                    std::process::exit(2);
                }
                match noko_plugin_web_cli::collect(&input).await {
                    Ok(output) => print_scrubbed(&output, &[], &env),
                    Err(error) => {
                        eprintln!("{error}");
                        std::process::exit(2);
                    }
                }
            } else if args.first().is_some_and(|arg| arg == "fetch") {
                let Some(path) = database_path() else {
                    eprintln!("Cannot determine database path");
                    std::process::exit(2);
                };
                let context = if std::env::var_os("NOKO_PLUGIN_ID").is_some() {
                    noko_plugin_web_cli::ExecutionContext::WorkflowPlugin
                } else {
                    noko_plugin_web_cli::ExecutionContext::StandaloneCli {
                        allow_private: false,
                    }
                };
                match noko_plugin_web_cli::fetch_strategy_with_context(
                    &args[1..],
                    &path,
                    context,
                    &env,
                )
                .await
                {
                    Ok(output) => println!("{output}"),
                    Err(error) => {
                        eprintln!("{error}");
                        std::process::exit(2);
                    }
                }
            } else if args.first().is_some_and(|arg| arg == "rest") {
                let context = if std::env::var_os("NOKO_PLUGIN_ID").is_some() {
                    noko_plugin_web_cli::ExecutionContext::WorkflowPlugin
                } else {
                    noko_plugin_web_cli::ExecutionContext::StandaloneCli {
                        allow_private: args.iter().any(|arg| arg == "--allow-private-network"),
                    }
                };
                match noko_plugin_web_cli::rest_with_context(&args[1..], context).await {
                    Ok((output, code)) => {
                        println!("{output}");
                        if code != 0 {
                            std::process::exit(code);
                        }
                    }
                    Err(error) => {
                        eprintln!("{error}");
                        std::process::exit(2);
                    }
                }
            } else if args.first().is_some_and(|arg| arg == "strategy") {
                let Some(path) = database_path() else {
                    eprintln!("Cannot determine database path");
                    std::process::exit(2);
                };
                let result = if args.get(1).is_some_and(|arg| arg == "learn") {
                    noko_plugin_web_cli::learn_feed_with_env(&args[2..], &path, &env).await
                } else if args.get(1).is_some_and(|arg| arg == "update") {
                    if let Some(name) = args.get(2) {
                        match noko_plugin_web_cli::strategy(&["show".into(), name.clone()], &path) {
                            Ok(_) => {
                                noko_plugin_web_cli::learn_feed_with_env(&args[2..], &path, &env)
                                    .await
                            }
                            Err(error) => Err(error),
                        }
                    } else {
                        Err("strategy update requires a URL".into())
                    }
                } else {
                    noko_plugin_web_cli::strategy(&args[1..], &path)
                };
                match result {
                    Ok(output) => print_scrubbed(&output, &args[2..], &env),
                    Err(error) => {
                        eprintln!("{error}");
                        std::process::exit(2);
                    }
                }
            } else {
                eprintln!("Command is not available");
                std::process::exit(2);
            }
        }
    }
}

fn print_scrubbed(
    output: &serde_json::Value,
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
) {
    match noko_plugin_web_cli::scrub_output(output, args, env) {
        Ok(output) => println!("{output}"),
        Err(_) => {
            eprintln!("REDACTION_FAILURE");
            std::process::exit(2);
        }
    }
}
