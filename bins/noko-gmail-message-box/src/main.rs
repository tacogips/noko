#![forbid(unsafe_code)]

fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let response =
        noko_plugin_gmail_cli::dispatch(noko_plugin_gmail_core::GmailMode::MessageBox, &args);
    if response.exit_code == 0 {
        println!("{}", response.output);
    } else {
        eprintln!("{}", response.output);
    }
    std::process::ExitCode::from(response.exit_code)
}
