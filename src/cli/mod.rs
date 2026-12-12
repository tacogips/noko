//! CLI argument dispatch.
#![forbid(unsafe_code)]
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
    if word == "--skill" {
        if args.len() == 1 {
            print!("{}", crate::skills::root());
            return ExitStatus::Success;
        }
        if help_follows_flags(args) {
            help::print();
            return ExitStatus::Success;
        }
        eprintln!("unexpected argument to {word}\n{USAGE_HINT}");
        return ExitStatus::Usage;
    }
    if word == "intent" {
        return intent_compat::reject(args);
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
        // The rejected token is not echoed: retired command names must not
        // reappear on user-facing surfaces (D12).
        eprintln!("unknown command\n{USAGE_HINT}");
        return ExitStatus::Usage;
    };
    if help_after_flags || args.get(1).is_some_and(|arg| is_help(arg)) {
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
    if is_standalone_skill_request(args) {
        print!("{}", crate::skills::for_command(top));
        return ExitStatus::Success;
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
        Err(error @ crate::composition::env::CaptureError::ConfigLocation(_)) => {
            eprintln!("{error}");
            return ExitStatus::Usage;
        }
        Err(error @ crate::composition::env::CaptureError::Home) => {
            eprintln!("{error}");
            return ExitStatus::Usage;
        }
        Err(error) => {
            eprintln!("{error}");
            return ExitStatus::Failure;
        }
    };
    // D39 §2.2: operational commands fail closed (exit 2) on invalid Stage B config admission;
    // `noko config *` and `noko version` inspect/bypass config admission directly.
    if !matches!(top, TopLevel::Config | TopLevel::Version)
        && let Err(error) = composition.runtime_config()
    {
        eprintln!("{error}");
        return ExitStatus::Usage;
    }
    let cancel = CancellationToken::new();
    let future = invocation.execute(&composition, cancel.clone());
    match signal_policy(args) {
        SignalPolicy::Send => signals::run_send(future, cancel).await,
        SignalPolicy::Server => signals::run_serve(future, cancel).await,
        SignalPolicy::OneShot => signals::run(future, cancel).await,
    }
}

const NON_CATALOGUED_SKILL_PATHS: &[&[&str]] = &[
    &["sandbox", "run"],
    &["package", "registry", "remove"],
    &["hook", "gemini"],
    &["model", "show"],
    &["provider", "save"],
];

fn is_standalone_skill_request(args: &[String]) -> bool {
    if args.len() < 2 || args.last().map(String::as_str) != Some("--skill") {
        return false;
    }
    let prefix = &args[..args.len() - 1];
    if prefix.iter().any(|token| {
        token.is_empty() || token.starts_with('-') || token.chars().any(|c| c.is_ascii_whitespace())
    }) {
        return false;
    }
    if prefix.len() == 1 {
        return true;
    }
    let mut tokens: Vec<&str> = prefix.iter().map(String::as_str).collect();
    if tokens[0] == "gql" {
        tokens[0] = "graphql";
    } else if tokens.len() > 2 && tokens[0] == "workflow" && tokens[1] == "package" {
        tokens.remove(0);
    }
    if NON_CATALOGUED_SKILL_PATHS.contains(&tokens.as_slice()) {
        return true;
    }
    inventory::cli_inventory().iter().any(|(path, _)| {
        let route: Vec<&str> = path
            .split_ascii_whitespace()
            .skip(1)
            .take_while(|token| !token.starts_with('-'))
            .collect();
        route.starts_with(&tokens)
    })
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
    /// `noko send` keeps its own interruption handling.
    Send,
}

fn signal_policy(args: &[String]) -> SignalPolicy {
    let second = args.get(1).map(String::as_str);
    let hosts = match args.first().map(String::as_str) {
        Some("send") => return SignalPolicy::Send,
        // `serve <word>` is a one-shot probe; only bare or flagged `serve` hosts.
        Some("serve") => second.is_none_or(|arg| arg.starts_with('-')),
        Some("task" | "events" | "mesh" | "specialist") => second == Some("serve"),
        _ => false,
    };
    if hosts {
        SignalPolicy::Server
    } else {
        SignalPolicy::OneShot
    }
}

#[cfg(test)]
mod dispatch_tests {
    use super::*;

    fn args(line: &str) -> Vec<String> {
        line.split_whitespace().map(str::to_owned).collect()
    }

    #[tokio::test]
    async fn unknown_routine_options_never_reach_execution() {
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
            // Unknown routine options keep Riela's JSON error (exit 1, see
            // tests/cli_routine.rs); other parse errors are usage errors.
            assert_ne!(main_entry(argv).await, ExitStatus::Success, "{line}");
        }
    }

    #[test]
    fn standalone_skill_requests_match_only_known_token_paths() {
        for line in [
            "workflow --skill",
            "workflow show --skill",
            "workflow definition history --skill",
            "workflow package install --skill",
            "package registry remove --skill",
            "workflow package registry remove --skill",
            "sandbox run --skill",
            "graphql send-manager-message --skill",
            "gql send-manager-message --skill",
            "config set --skill",
            "hook gemini --skill",
            "model show --skill",
            "provider save --skill",
        ] {
            assert!(is_standalone_skill_request(&args(line)), "{line}");
        }
        for line in [
            "graphql send-manager-message --workflow w --execution e --message --skill",
            "gql send-manager-message --workflow w --execution e --message --skill",
            "config set paths.database --skill",
            "workflow definition typo --skill",
            "board unknown --skill",
            "workflow show --skill extra",
            "plugin exec reader -- --skill",
        ] {
            assert!(!is_standalone_skill_request(&args(line)), "{line}");
        }
        let quoted = ["workflow", "definition history", "--skill"].map(str::to_owned);
        assert!(!is_standalone_skill_request(&quoted));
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
