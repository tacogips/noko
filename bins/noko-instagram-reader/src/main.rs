#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args == ["--version"] {
        println!("{}", env!("CARGO_PKG_VERSION"));
        return;
    }
    if args == ["--help"] || args == ["-h"] {
        println!("Usage: noko-instagram-reader <command> [options]");
        return;
    }
    let parsed = match noko_plugin_instagram_cli::scan(&args) {
        Ok(value) => value,
        Err(message) => {
            eprintln!(
                "{}",
                noko_plugin_instagram_cli::error("CONFIG_INVALID", message)
            );
            std::process::exit(3);
        }
    };
    let env = std::env::vars().collect();
    match noko_plugin_instagram_cli_reader::run(&parsed, &env).await {
        Ok(response) => println!(
            "{}",
            noko_plugin_instagram_cli::success(response.data, response.paging)
        ),
        Err((status, code)) => {
            eprintln!("{}", noko_plugin_instagram_cli::error(code, code));
            std::process::exit(status);
        }
    }
}
