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
    let help_after_flags = help_follows_flags(args);
    let Some(top) = TopLevel::from_word(word) else {
        if help_after_flags && word.starts_with('-') {
            help::print();
            return ExitStatus::Success;
        }
        eprintln!("unknown command: {word}");
        return ExitStatus::Usage;
    };
    if help_after_flags || args.get(1).is_some_and(|arg| is_help(arg)) {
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
    match signal_policy(args) {
        SignalPolicy::Server => signals::run_serve(future, cancel).await,
        SignalPolicy::OneShot => signals::run(future, cancel).await,
    }
}

fn is_help(arg: &str) -> bool {
    matches!(arg, "--help" | "-h")
}

/// Whether help is requested somewhere after a flag. Parsers may reject or act on
/// such input, so it is answered before parsing. Arguments after `--` are operands.
fn help_follows_flags(args: &[String]) -> bool {
    args.iter()
        .take_while(|arg| *arg != "--")
        .skip_while(|arg| !arg.starts_with('-'))
        .skip(1)
        .any(|arg| is_help(arg))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SignalPolicy {
    /// An interrupted command reports failure.
    OneShot,
    /// A long-running host reports the status of its orderly shutdown.
    Server,
}

fn signal_policy(args: &[String]) -> SignalPolicy {
    let second = args.get(1).map(String::as_str);
    let hosts = match args.first().map(String::as_str) {
        // `serve <word>` is a one-shot probe; only bare or flagged `serve` hosts.
        Some("serve") => second.is_none_or(|arg| arg.starts_with('-')),
        Some("task" | "events") => second == Some("serve"),
        _ => false,
    };
    if hosts {
        SignalPolicy::Server
    } else {
        SignalPolicy::OneShot
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(line: &str) -> Vec<String> {
        line.split_whitespace().map(str::to_owned).collect()
    }

    #[tokio::test]
    async fn unknown_routine_options_are_usage_errors() {
        for line in [
            "noko routine list --bogus",
            "noko routine list --limit=1",
            "noko routine list --bogus=value",
            "noko routine inspect fixture-id --bogus",
            "noko routine delete fixture-id --routine-store=fixture",
            "noko routine create --name=fixture",
        ] {
            let argv = args(line);
            // Guard the premise: nothing here may reach command execution.
            assert!(
                crate::commands::parse(TopLevel::Routine, &argv[2..]).is_err(),
                "{line}"
            );
            assert_eq!(main_entry(argv).await, ExitStatus::Usage, "{line}");
        }
    }

    #[test]
    fn serve_probes_are_one_shot_and_hosts_are_servers() {
        for line in [
            "serve status",
            "serve health",
            "serve overview",
            "serve graphql",
            "task list",
            "events list",
            "run serve",
        ] {
            assert_eq!(signal_policy(&args(line)), SignalPolicy::OneShot, "{line}");
        }
        for line in ["serve", "serve --port 0", "task serve", "events serve"] {
            assert_eq!(signal_policy(&args(line)), SignalPolicy::Server, "{line}");
        }
    }

    #[test]
    fn help_is_recognized_after_flags_but_not_after_the_terminator() {
        for line in [
            "run --output json --help",
            "serve --port 1 -h",
            "task list --limit=1 --help",
            "--verbose run --help",
        ] {
            assert!(help_follows_flags(&args(line)), "{line}");
        }
        for line in [
            "run --help",
            "serve status --help",
            "run --output json",
            "plugin action id act -- --help",
            "plugin action id act --dry-run -- --help",
        ] {
            assert!(!help_follows_flags(&args(line)), "{line}");
        }
    }
}
