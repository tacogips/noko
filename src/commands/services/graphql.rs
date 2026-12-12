//! In-process GraphQL command family.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;
mod manager;
pub(super) mod schema;
mod session;

struct Command {
    top: TopLevel,
    action: String,
    query: Option<String>,
    query_file: bool,
    operation: Option<String>,
    variables: serde_json::Value,
    session_args: Vec<String>,
    help: bool,
}
pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    let mut it = argv.iter();
    let action = it.next().cloned().unwrap_or_default();
    if action.is_empty() || action == "--help" || action == "-h" {
        return Ok(Box::new(Command {
            top,
            action,
            query: None,
            query_file: false,
            operation: None,
            variables: serde_json::json!({}),
            session_args: vec![],
            help: true,
        }));
    }
    if matches!(
        action.as_str(),
        "manager-session"
            | "send-manager-message"
            | "replay-communication"
            | "retry-communication-delivery"
            | "retry-communication"
    ) {
        return manager::parse(top, &action, &argv[1..]);
    }
    if !matches!(
        action.as_str(),
        "schema"
            | "execute"
            | "document"
            | "session"
            | "inspect-session"
            | "workflow-session"
            | "session-health"
            | "session-progress"
    ) {
        return Err(UsageError("unknown graphql command".into()));
    }
    let mut command = Command {
        top,
        action,
        query: None,
        query_file: false,
        operation: None,
        variables: serde_json::json!({}),
        session_args: vec![],
        help: false,
    };
    let mut sources = 0;
    let mut positionals = 0;
    while let Some(arg) = it.next() {
        if arg == "--help" || arg == "-h" {
            command.help = true;
            continue;
        }
        if arg == "--include-children" && command.action == "session-progress" {
            command.session_args.push(arg.clone());
            continue;
        }
        if arg.starts_with('-') {
            let value = it
                .next()
                .ok_or_else(|| UsageError(format!("missing value for {arg}")))?;
            match (command.action.as_str(), arg.as_str()) {
                (
                    "execute" | "document",
                    "--query" | "--document" | "--query-file" | "--document-file",
                ) => {
                    sources += 1;
                    command.query_file = arg.ends_with("-file");
                    command.query = Some(value.clone());
                }
                ("execute" | "document", "--operation-name") => {
                    command.operation = Some(value.clone())
                }
                ("execute" | "document", "--variables") => {
                    command.variables = serde_json::from_str(value)
                        .map_err(|_| UsageError("variables must be a JSON object".into()))?;
                    if !command.variables.is_object() {
                        return Err(UsageError("variables must be a JSON object".into()));
                    }
                }
                (
                    "session" | "inspect-session" | "workflow-session" | "session-health"
                    | "session-progress",
                    "--output",
                ) if matches!(value.as_str(), "json" | "jsonl" | "text") => {
                    command.session_args.extend([arg.clone(), value.clone()]);
                }
                (
                    "session" | "inspect-session" | "workflow-session" | "session-health"
                    | "session-progress",
                    "--output",
                ) => return Err(UsageError(format!("unsupported output format: {value}"))),
                _ => return Err(UsageError(format!("unknown option: {arg}"))),
            }
        } else {
            positionals += 1;
            command.session_args.push(arg.clone());
        }
    }
    if !command.help
        && ((matches!(command.action.as_str(), "execute" | "document")
            && (sources != 1 || positionals != 0))
            || (command.action == "schema" && positionals != 0)
            || (command.action.starts_with("session")
                || matches!(
                    command.action.as_str(),
                    "inspect-session" | "workflow-session"
                ))
                && positionals != 1)
    {
        return Err(UsageError("invalid arguments".into()));
    }
    Ok(Box::new(command))
}
pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Gql => {
            "Usage: noko gql <schema|execute|document|session|inspect-session|workflow-session|session-health|session-progress>"
        }
        _ => {
            "Usage: noko graphql <schema|execute|document|session|inspect-session|workflow-session|session-health|session-progress>"
        }
    }
}
impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!("{}", help(self.top));
                let path = format!("noko graphql {}", self.action);
                if let Some(options) = noko_surface::catalog()
                    .iter()
                    .flat_map(|op| op.bindings)
                    .find_map(|binding| match binding {
                        noko_surface::Binding::Cli {
                            path: candidate,
                            options,
                        } if *candidate == path => Some(*options),
                        _ => None,
                    })
                {
                    println!("Options: {}", options.join(" "));
                }
                if matches!(
                    self.action.as_str(),
                    "session"
                        | "inspect-session"
                        | "workflow-session"
                        | "session-health"
                        | "session-progress"
                ) {
                    println!(
                        "Output: json and jsonl each emit one compact JSON object; text emits key: value lines."
                    );
                }
                return ExitStatus::Success;
            }
            if matches!(
                self.action.as_str(),
                "session"
                    | "inspect-session"
                    | "workflow-session"
                    | "session-health"
                    | "session-progress"
            ) {
                return session::run(&self.action, &self.session_args, ctx).await;
            }
            let query = if self.query_file {
                match std::fs::read_to_string(self.query.as_deref().unwrap_or_default()) {
                    Ok(query) => Some(query),
                    Err(error) => {
                        eprintln!("cannot read query file: {error}");
                        return ExitStatus::Failure;
                    }
                }
            } else {
                self.query
            };
            match schema::run(ctx, &self.action, query, self.operation, self.variables).await {
                Ok(status) => status,
                Err(e) => {
                    eprintln!("{e}");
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
    fn rejects_removed_session_store_flag() {
        assert!(
            parse(
                TopLevel::Graphql,
                &[
                    "session".into(),
                    "sess-1".into(),
                    "--session-store".into(),
                    "/tmp".into()
                ]
            )
            .is_err()
        );
        assert!(
            parse(
                TopLevel::Graphql,
                &[
                    "manager-session".into(),
                    "mgr-1".into(),
                    "--session-store".into(),
                    "/tmp".into()
                ]
            )
            .is_err()
        );
    }
}
