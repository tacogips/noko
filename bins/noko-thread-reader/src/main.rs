#![forbid(unsafe_code)]
#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    match noko_plugin_thread_cli_reader::run(&args, &env).await {
        Ok(output) => println!("{output}"),
        Err(error) => {
            eprintln!("error: {error}");
            let code = if error == noko_plugin_thread_core::redact::RedactionFailure.to_string()
                || error == "invalid Threads input"
                || error == "unknown reader command"
            {
                2
            } else {
                1
            };
            std::process::exit(code);
        }
    }
}
