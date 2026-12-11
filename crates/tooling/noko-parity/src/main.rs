//! Development parity command.
use noko_workspace_hack as _;
mod cli;

fn main() {
    if let Err(error) = cli::run(
        std::env::var_os("HOME"),
        std::env::var_os("PATH").unwrap_or_default(),
        std::env::args().skip(1).collect(),
    ) {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
