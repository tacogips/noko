//! Session and loop command dispatch.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_cliargs::{Scanner, Token};
use noko_surface::Binding;
use std::{collections::BTreeMap, future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

mod baseline;
mod gates;
mod inspect;
mod loops;
mod mutations;
mod prune;
mod resume;
mod terminal;

struct Command {
    top: TopLevel,
    action: String,
    positional: Vec<String>,
    options: BTreeMap<String, Vec<String>>,
    help: bool,
}
impl Command {
    fn value(&self, key: &str) -> Option<&str> {
        self.options
            .get(key)
            .and_then(|v| v.last())
            .map(String::as_str)
    }
}

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    if top == TopLevel::Loop
        && argv.first().is_some_and(|s| s == "start")
        && !argv.iter().any(|s| s == "--help" || s == "-h")
    {
        return super::run::parse(TopLevel::Loop, &argv[1..]);
    }
    let mut scan = Scanner::new(argv);
    let mut tokens = Vec::new();
    while let Some(t) = scan.next_token() {
        tokens.push(t);
    }
    if tokens.is_empty()
        || matches!(tokens.first(), Some(Token::LongFlag(s)) if s == "help")
        || matches!(tokens.first(), Some(Token::ShortFlag(s)) if s == "h")
    {
        return Ok(Box::new(Command {
            top,
            action: String::new(),
            positional: vec![],
            options: BTreeMap::new(),
            help: true,
        }));
    }
    let Some(Token::Positional(action)) = tokens.first() else {
        return Err(UsageError(help(top).into()));
    };
    let mut action = action.clone();
    let mut index = 1;
    if top == TopLevel::Loop
        && action == "baseline"
        && let Some(Token::Positional(sub)) = tokens.get(index)
        && matches!(sub.as_str(), "set" | "show" | "clear")
    {
        action.push(' ');
        action.push_str(sub);
        index += 1;
    }
    let path = format!("noko {} {action}", top.name());
    let binding = noko_surface::catalog()
        .iter()
        .flat_map(|op| op.bindings)
        .find_map(|b| match b {
            Binding::Cli { path: p, options } if *p == path => Some(*options),
            _ => None,
        })
        .ok_or_else(|| UsageError(help(top).into()))?;
    let mut command = Command {
        top,
        action,
        positional: vec![],
        options: BTreeMap::new(),
        help: false,
    };
    while index < tokens.len() {
        match &tokens[index] {
            Token::Positional(v) => command.positional.push(v.clone()),
            Token::LongFlag(name) if name == "help" => command.help = true,
            Token::ShortFlag(name) if name == "h" => command.help = true,
            Token::LongFlag(name) => {
                let option = format!("--{name}");
                if !binding.contains(&option.as_str()) {
                    return Err(unknown_option(&path, &option));
                }
                let boolean = matches!(
                    noko_surface::cli_option_arity(&path, &option),
                    Some(noko_surface::CliOptionArity::Boolean)
                );
                let value = if boolean {
                    String::new()
                } else {
                    index += 1;
                    match tokens.get(index) {
                        Some(Token::Positional(v)) => v.clone(),
                        _ => return Err(UsageError(format!("missing value for {option}"))),
                    }
                };
                command.options.entry(name.clone()).or_default().push(value);
            }
            Token::AttachedValue { flag, value } => {
                let option = format!("--{flag}");
                if !binding.contains(&option.as_str()) && option == "--scope" {
                    return Err(unknown_option(&path, &option));
                }
                if !binding.contains(&option.as_str())
                    || value.is_empty()
                    || matches!(
                        noko_surface::cli_option_arity(&path, &option),
                        Some(noko_surface::CliOptionArity::Boolean)
                    )
                {
                    return Err(UsageError(format!("invalid option: {option}")));
                }
                command
                    .options
                    .entry(flag.clone())
                    .or_default()
                    .push(value.clone());
            }
            _ => return Err(UsageError("invalid arguments".into())),
        }
        index += 1;
    }
    if let Some(output) = command.value("output")
        && output != "json"
        && !(output == "table"
            && matches!(
                (top, command.action.as_str()),
                (TopLevel::Session, "list" | "latest") | (TopLevel::Loop, "list" | "history")
            ))
        && !(output == "text"
            && matches!(
                (top, command.action.as_str()),
                (TopLevel::Session, "reconcile" | "monitor" | "progress")
            ))
    {
        return Err(UsageError(format!(
            "unsupported output format: {output} (supported: json)"
        )));
    }
    Ok(Box::new(command))
}
fn unknown_option(path: &str, option: &str) -> UsageError {
    if path == "noko session prune" && option == "--scope" {
        UsageError(prune::SCOPE_REJECTED.into())
    } else {
        UsageError(format!("unknown option: {option}"))
    }
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Session => "Usage: noko session <action> [arguments]",
        TopLevel::Loop => "Usage: noko loop <action> [arguments]",
        _ => unreachable!(),
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                if self.action.is_empty() {
                    println!("{}", help(self.top));
                } else {
                    let path = format!("noko {} {}", self.top.name(), self.action);
                    if let Some(options) = noko_surface::catalog()
                        .iter()
                        .flat_map(|op| op.bindings)
                        .find_map(|b| match b {
                            Binding::Cli { path: p, options } if *p == path => Some(*options),
                            _ => None,
                        })
                    {
                        println!("Usage: {path} [arguments]\nOptions: {}", options.join(" "));
                    }
                }
                return ExitStatus::Success;
            }
            if self.top == TopLevel::Session && self.action == "resume" {
                return resume::run(&self, ctx, cancel).await;
            }
            if self.top == TopLevel::Loop && self.action == "recover" {
                let result = async {
                    let id = self.positional.first().ok_or("missing session id")?;
                    if self.value("from-step").is_some() && self.value("from-gate").is_some() {
                        return Err("choose either --from-step or --from-gate".to_owned());
                    }
                    let step = if let Some(step) = self.value("from-step") {
                        step.to_owned()
                    } else if let Some(gate) = self.value("from-gate") {
                        use noko_session::SessionStore;
                        let store =
                            crate::composition::session_store::LocalSessionStore::open_configured(
                                ctx,
                            )
                            .map_err(|e| e.to_string())?;
                        let session =
                            noko_session::SessionId::new(id.clone()).map_err(|e| e.to_string())?;
                        let snapshot = store.store.load(&session).map_err(|e| e.to_string())?;
                        let policy = gates::policy(&store, ctx, &snapshot)?
                            .ok_or("workflow defines no gates")?;
                        policy
                            .gates
                            .iter()
                            .find(|g| g.id == gate)
                            .ok_or("gate not found")?
                            .step_id
                            .clone()
                    } else {
                        return Err("specify --from-step or --from-gate".to_owned());
                    };
                    let rerun = Command {
                        top: TopLevel::Session,
                        action: "rerun".into(),
                        positional: vec![id.clone(), step],
                        options: BTreeMap::new(),
                        help: false,
                    };
                    mutations::run(&rerun, ctx).await
                }
                .await;
                return match result {
                    Ok(status) => status,
                    Err(error) => {
                        eprintln!("{error}");
                        ExitStatus::Failure
                    }
                };
            }
            if self.top == TopLevel::Session && matches!(self.action.as_str(), "rerun" | "continue")
            {
                return match mutations::run(&self, ctx).await {
                    Ok(status) => status,
                    Err(error) => {
                        eprintln!("{error}");
                        ExitStatus::Failure
                    }
                };
            }
            if self.top == TopLevel::Session && self.action == "prune" {
                return match prune::run(&self, ctx) {
                    Ok(status) => status,
                    Err(error) => {
                        eprintln!("{error}");
                        ExitStatus::Failure
                    }
                };
            }
            match if self.top == TopLevel::Loop {
                loops::run(&self, ctx)
            } else {
                inspect::run(&self, ctx)
            } {
                Ok(status) => status,
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_and_loop_reject_removed_path_and_registry_flags() {
        for (top, argv) in [
            (TopLevel::Session, vec!["list", "--session-store", "/tmp/s"]),
            (TopLevel::Session, vec!["monitor", "--event-root", "/tmp/e"]),
            (
                TopLevel::Session,
                vec!["prune", "--artifact-root", "/tmp/a"],
            ),
            (TopLevel::Loop, vec!["start", "x", "--from-registry"]),
        ] {
            let argv: Vec<String> = argv.into_iter().map(String::from).collect();
            assert!(
                matches!(parse(top, &argv), Err(UsageError(_))),
                "expected UsageError for {top:?} {argv:?}"
            );
        }
    }
}
