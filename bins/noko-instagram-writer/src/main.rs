#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    #[cfg(feature = "mock-provider")]
    if let Ok(origin) = std::env::var("NOKO_INSTAGRAM_MOCK_ORIGIN") {
        noko_plugin_instagram_core::transport::set_mock_origin(origin);
    }
    if is_version(&args) {
        println!("{}", env!("CARGO_PKG_VERSION"));
        return;
    }
    if args.iter().enumerate().any(|(index, arg)| {
        (arg == "--help" || arg == "-h")
            && (index == 0
                || !matches!(
                    args[index - 1].as_str(),
                    "--config"
                        | "--profile"
                        | "--cursor"
                        | "--after"
                        | "--field"
                        | "--account"
                        | "--body-file"
                        | "--signature"
                        | "--username"
                        | "--max-width"
                        | "--comments-limit"
                        | "--comments-after"
                        | "--account-id"
                        | "--media-id"
                        | "--comment-id"
                        | "--metric"
                        | "--period"
                        | "--query"
                        | "--hashtag-id"
                        | "--url"
                        | "--catalog-id"
                        | "--product-id"
                        | "--recipient-igsid"
                        | "--conversation-id"
                        | "--message-id"
                        | "--instagram-scoped-user-id"
                        | "--limit"
                ))
    }) {
        println!(
            "Usage: noko-instagram-writer <command> [options]\n  Commands: config validate, doctor --offline, publish, upload, moderate, send, template, ice-breakers, persistent-menu, shopping\n  subscriptions subscribe --account <id> --field <name>... --yes\n  subscriptions delete --account <id> --yes"
        );
        return;
    }
    let parsed = match noko_plugin_instagram_cli::scan(&args) {
        Ok(value) => value,
        Err(message) => {
            eprintln!(
                "{}",
                noko_plugin_instagram_cli::error("CONFIG_INVALID", message)
            );
            std::process::exit(2);
        }
    };
    let env = std::env::vars().collect();
    match noko_plugin_instagram_cli_writer::run(&parsed, &env).await {
        Ok(data) => println!("{}", noko_plugin_instagram_cli::success(data, None)),
        Err((status, code)) => {
            if code == "REDACTION_FAILURE" {
                std::process::exit(status);
            }
            eprintln!("{}", noko_plugin_instagram_cli::error(code, code));
            std::process::exit(status);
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
