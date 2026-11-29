#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let env = std::env::vars().collect();
    let code = noko_plugin_webhooky_cli::run(&args, &env).await;
    std::process::exit(code);
}
