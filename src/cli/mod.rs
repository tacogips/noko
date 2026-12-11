//! CLI argument dispatch.
pub mod exit;
mod help;
mod hidden;
mod intent_compat;
pub mod inventory;
mod positional_help;
mod signals;
pub mod superseded;
pub mod toplevel;
use exit::ExitStatus;
use tokio_util::sync::CancellationToken;
use toplevel::TopLevel;

/// Printed with every usage error that does not already include usage text.
const USAGE_HINT: &str = "usage: noko <command> [options] (run `noko --help` for commands)";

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
        eprintln!("unknown command\n{USAGE_HINT}");
        return ExitStatus::Usage;
    }
    if matches!(word.as_str(), "-h" | "--help" | "help") {
        help::print();
        return ExitStatus::Success;
    }
    if matches!(word.as_str(), "-V" | "--version") {
        if args.len() != 1 {
            eprintln!("unexpected argument to {word}\n{USAGE_HINT}");
            return ExitStatus::Usage;
        }
        println!("{}", noko_buildinfo::format_version("noko"));
        return ExitStatus::Success;
    }
    if word == "intent" {
        return intent_compat::reject(args);
    }
    if let Some(message) = superseded::diagnostic(args) {
        eprintln!("{message}");
        return ExitStatus::Usage;
    }
    let Some(top) = TopLevel::from_word(word) else {
        // The rejected token is not echoed: retired command names must not
        // reappear on user-facing surfaces (D12).
        eprintln!("unknown command\n{USAGE_HINT}");
        return ExitStatus::Usage;
    };
    if args
        .get(1)
        .is_some_and(|arg| arg == "--help" || arg == "-h")
    {
        println!("{}", crate::commands::help(top));
        return ExitStatus::Success;
    }
    // Resolve a known command prefix before examining its operands. Help may
    // appear before or after positional arguments, but unknown commands still
    // go through normal parsing.
    if requests_help(args) {
        let inventory = inventory::cli_inventory();
        for end in (2..=args.len()).rev() {
            if args[..end].iter().any(|arg| arg.starts_with('-')) {
                continue;
            }
            let path = format!("noko {}", args[..end].join(" "));
            if let Some(usage) = additional_help(&path) {
                println!("{usage}");
                return ExitStatus::Success;
            }
            // The short GraphQL alias has one catalog binding for its root,
            // while its leaves share the canonical command's grammar.
            if path.starts_with("noko gql ")
                && let Some(operands) = positional_help::operands(&path)
            {
                println!("Usage: {path} {operands}");
                return ExitStatus::Success;
            }
            if let Some((_, options)) = inventory.iter().find(|(candidate, _)| *candidate == path) {
                let operands = positional_help::operands(&path).unwrap_or("[arguments]");
                println!("Usage: {path} {operands}");
                if !options.is_empty() {
                    println!("Options: {}", options.join(" "));
                }
                if path == "noko session prune" {
                    println!(
                        "session prune processes one store: --session-store DIR (default the user store).\n\
                         --scope is not accepted. Artifact directories that the store does not own are\n\
                         kept, listed in skippedArtifacts, and their cleanup stays pending until removed."
                    );
                }
                return ExitStatus::Success;
            }
        }
    }
    let invocation = match crate::commands::parse(top, &args[1..]) {
        Ok(invocation) => invocation,
        Err(error) => {
            let message = error.to_string();
            if top == TopLevel::Routine
                && let Some(option) = message.strip_prefix("unknown option: ")
                && let Some(action) = args.get(1)
            {
                let option = option.split('=').next().unwrap_or(option);
                println!(
                    "{}",
                    serde_json::json!({
                        "command": action,
                        "error": format!("Unknown option '{option}'"),
                        "exitCode": 1,
                        "scope": "routine"
                    })
                );
                return ExitStatus::Failure;
            }
            eprintln!("{message}");
            if !message.to_ascii_lowercase().contains("usage") {
                eprintln!("{USAGE_HINT}");
            }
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
    if word == "send" {
        signals::run_send(future, cancel).await
    } else if word == "serve"
        || (word == "mesh" && args.get(1).is_some_and(|arg| arg == "serve"))
        || (word == "specialist" && args.get(1).is_some_and(|arg| arg == "serve"))
        || (matches!(word.as_str(), "task" | "events")
            && args.get(1).is_some_and(|arg| arg == "serve"))
    {
        signals::run_serve(future, cancel).await
    } else {
        signals::run(future, cancel).await
    }
}

/// Whether a help flag follows the command words. Everything after the first
/// `--` belongs to the invoked program, so it is never read as Noko's help.
fn requests_help(args: &[String]) -> bool {
    args.iter()
        .take_while(|arg| *arg != "--")
        .skip(2)
        .any(|arg| matches!(arg.as_str(), "--help" | "-h"))
}

/// Non-catalogued command groups and leaves still dispatched by the CLI.
fn additional_help(path: &str) -> Option<&'static str> {
    match path {
        "noko workflow package" => Some(
            "Usage: noko workflow package <subcommand> [arguments]\nSubcommands: init, pack, validate, install, ci, list, search, status, update, remove, checkout, run, temp-run, publish, registry",
        ),
        "noko board show" => Some("Usage: noko board show <id> [--output text|json]"),
        "noko board move" => Some("Usage: noko board move <id> (--parent <id> | --root)"),
        "noko board locate" => Some("Usage: noko board locate <id> --parent <id>"),
        "noko board unlocate" => Some("Usage: noko board unlocate <id> --parent <id>"),
        "noko board status" => {
            Some("Usage: noko board status <id> <status> --expected-revision <n>")
        }
        "noko board comment" => {
            Some("Usage: noko board comment <id> --body <text> [--reply-to <comment-id>]")
        }
        "noko board promote" => Some("Usage: noko board promote <comment-id>"),
        "noko board link" => Some("Usage: noko board link <id> (--drone <id> | --note <id>)"),
        "noko board view" => {
            Some("Usage: noko board view <parent-id | topic:slug> [--output text|json]")
        }
        "noko hook gemini" => Some("Usage: noko hook gemini [--dry-run | FILE]"),
        "noko mesh peer" => Some("Usage: noko mesh peer <add|remove|list> [arguments]"),
        "noko mesh delegate-policy" => {
            Some("Usage: noko mesh delegate-policy <set|show> NODE [--allow-tags TAGS]")
        }
        "noko model show" => Some("Usage: noko model show ID [--output text|json]"),
        "noko task list" => {
            Some("Usage: noko task list [--session-store DIR] [--output text|json] [--limit N]")
        }
        "noko task show" => Some("Usage: noko task show <task-id> [--session-store DIR]"),
        "noko provider save" => Some("Usage: noko provider save ID --driver DRIVER [options]"),
        "noko plugin config" => Some(
            "Usage: noko plugin config <show|deny|allow|set-auto-install|set-sandbox|set-egress> [arguments]",
        ),
        "noko plugin config show" => Some("Usage: noko plugin config show"),
        "noko plugin config deny" => Some("Usage: noko plugin config deny <rule>"),
        "noko plugin config allow" => Some("Usage: noko plugin config allow <rule>"),
        "noko plugin config set-auto-install" => {
            Some("Usage: noko plugin config set-auto-install VALUE\nVALUE: on or off")
        }
        "noko plugin config set-sandbox" => Some(
            "Usage: noko plugin config set-sandbox VALUE [--release <id>]\nVALUE: true or false",
        ),
        "noko plugin config set-egress" => Some(
            "Usage: noko plugin config set-egress --release <id> (--clear | --allow-host <host> [--allow-host <host>...])",
        ),
        "noko sandbox container" => {
            Some("Usage: noko sandbox container <list|register|remove|default|show> [arguments]")
        }
        "noko workflow definition" => Some(
            "Usage: noko workflow definition <history|show|diff|update|update-prompt|export|import|restore|undo|redo|prune|purge-history> [arguments]",
        ),
        "noko workflow manifest" => Some("Usage: noko workflow manifest validate [arguments]"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::requests_help;

    fn args(words: &[&str]) -> Vec<String> {
        words.iter().map(|word| (*word).to_owned()).collect()
    }

    #[test]
    fn help_scan_stops_at_the_first_terminator() {
        for words in [
            &["plugin", "exec", "reader", "--help"][..],
            &["plugin", "exec", "-h", "reader"],
            &["session", "prune", "--help", "--", "x"],
        ] {
            assert!(requests_help(&args(words)), "{words:?}");
        }
        for words in [
            &["plugin", "exec", "reader", "--", "--help"][..],
            &["plugin", "exec", "reader", "--", "-h"],
            &["plugin", "action", "fixture", "run", "--", "--help"],
            &["plugin", "--", "reader", "--help"],
            &["plugin", "exec", "--", "reader", "--", "-h"],
        ] {
            assert!(!requests_help(&args(words)), "{words:?}");
        }
    }
}
