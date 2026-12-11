#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args == ["--version"] {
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
            "Usage: noko-instagram-reader <command> [options]\n  Commands: config validate, doctor --offline, account, accounts, media, comments, insights, stories, oembed, hashtags, mentions, shopping, messaging, publishing-limit, live-media, tagged-media\n  webhooks decode --body-file <path> --signature <sha256=...>\n  webhooks subscriptions [--account <id>]"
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
    match noko_plugin_instagram_cli_reader::run(&parsed, &env).await {
        Ok(response) => println!(
            "{}",
            noko_plugin_instagram_cli::success(response.data, response.paging)
        ),
        Err((status, code)) => {
            if code == "REDACTION_FAILURE" {
                std::process::exit(status);
            }
            eprintln!("{}", noko_plugin_instagram_cli::error(code, code));
            std::process::exit(status);
        }
    }
}
