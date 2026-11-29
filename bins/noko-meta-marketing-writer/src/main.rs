#![forbid(unsafe_code)]

fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = noko_plugin_meta_cli_writer::run(&args);
    eprintln!("{}", result.message);
    std::process::ExitCode::from(result.exit_code)
}
