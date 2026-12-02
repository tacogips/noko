//! CLI argument dispatch.
pub mod exit;
mod help;
mod hidden;
pub mod inventory;
mod signals;
pub mod superseded;
pub mod toplevel;
use exit::ExitStatus;
use tokio_util::sync::CancellationToken;
use toplevel::TopLevel;

pub async fn main_entry(argv: Vec<String>) -> ExitStatus {
    let args = argv.get(1..).unwrap_or_default();
    let Some(word) = args.first() else {
        help::print();
        return ExitStatus::Success;
    };
    if word.starts_with("__noko-") {
        if hidden::known(word) && args.len() == 1 {
            let cancel = CancellationToken::new();
            return signals::run_hidden(
                crate::composition::hidden::run(word, cancel.clone()),
                cancel,
            )
            .await;
        }
        eprintln!("unknown command: {word}");
        return ExitStatus::Usage;
    }
    if matches!(word.as_str(), "-h" | "--help" | "help") {
        help::print();
        return ExitStatus::Success;
    }
    if let Some(message) = superseded::diagnostic(args) {
        eprintln!("{message}");
        return ExitStatus::Usage;
    }
    let Some(top) = TopLevel::from_word(word) else {
        eprintln!("unknown command: {word}");
        return ExitStatus::Usage;
    };
    if args
        .get(1)
        .is_some_and(|arg| arg == "--help" || arg == "-h")
    {
        println!("{}", crate::commands::help(top));
        return ExitStatus::Success;
    }
    let invocation = match crate::commands::parse(top, &args[1..]) {
        Ok(invocation) => invocation,
        Err(error) => {
            eprintln!("{error}");
            return ExitStatus::Usage;
        }
    };
    let composition = match crate::composition::env::capture() {
        Ok(composition) => composition,
        Err(error) => {
            eprintln!("{error}");
            return ExitStatus::Failure;
        }
    };
    let cancel = CancellationToken::new();
    let future = invocation.execute(&composition, cancel.clone());
    if word == "serve"
        || (matches!(word.as_str(), "task" | "events")
            && args.get(1).is_some_and(|arg| arg == "serve"))
    {
        signals::run_serve(future, cancel).await
    } else {
        signals::run(future, cancel).await
    }
}
