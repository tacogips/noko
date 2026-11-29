#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    let result = noko_plugin_resend_cli_reader::run(&args, &env).await;
    print!("{}", result.stdout);
    eprint!("{}", result.stderr);
    if result.code != 0 {
        std::process::exit(result.code);
    }
}
