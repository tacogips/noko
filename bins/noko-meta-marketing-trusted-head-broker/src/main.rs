#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    std::process::exit(noko_plugin_meta_cli_broker::run(std::env::args().skip(1)).await);
}
