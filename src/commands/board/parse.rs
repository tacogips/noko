use super::{Command, UsageError};
use noko_cliargs::{Scanner, Token};
use std::collections::BTreeMap;

pub(super) fn parse(argv: &[String]) -> Result<Command, UsageError> {
    let mut scan = Scanner::new(argv);
    let action = match scan.next_token() {
        Some(Token::Positional(value)) => value,
        _ => return Err(UsageError("expected board subcommand".into())),
    };
    let mut args = Vec::new();
    let mut flags = BTreeMap::new();
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) => args.push(value),
            Token::LongFlag(flag) => {
                let value = if flag == "root" {
                    "true".into()
                } else {
                    scan.consume_value(true)
                        .map_err(|_| UsageError(format!("missing value for --{flag}")))?
                };
                if flags.insert(flag.clone(), value).is_some() {
                    return Err(UsageError(format!("duplicate option --{flag}")));
                }
            }
            _ => return Err(UsageError("invalid board arguments".into())),
        }
    }
    let allowed: &[&str] = match action.as_str() {
        "list" => &["parent", "topic", "status", "output"],
        "show" | "view" => &["output"],
        "create" => &["title", "parent", "topic", "kind", "status"],
        "move" => &["parent", "root"],
        "locate" | "unlocate" => &["parent"],
        "status" => &["expected-revision"],
        "comment" => &["body", "reply-to"],
        "promote" => &[],
        "link" => &["drone", "note"],
        _ => return Err(UsageError("unknown board subcommand".into())),
    };
    if flags.keys().any(|key| !allowed.contains(&key.as_str()))
        || !matches!(
            flags.get("output").map(String::as_str),
            None | Some("text" | "json")
        )
    {
        return Err(UsageError("invalid board option".into()));
    }
    let has = |key: &str| flags.contains_key(key);
    let valid = match action.as_str() {
        "list" => args.is_empty() && !(has("parent") && has("topic")),
        "show" | "view" | "promote" => args.len() == 1,
        "create" => args.is_empty() && has("title") && (has("parent") ^ has("topic")),
        "move" => args.len() == 1 && (has("parent") ^ has("root")),
        "locate" | "unlocate" => args.len() == 1 && has("parent"),
        "status" => {
            args.len() == 2
                && has("expected-revision")
                && flags["expected-revision"].parse::<u64>().is_ok()
        }
        "comment" => args.len() == 1 && has("body"),
        "link" => args.len() == 1 && (has("drone") ^ has("note")),
        _ => false,
    };
    if !valid {
        return Err(UsageError("invalid board arguments".into()));
    }
    if let Some(kind) = flags.get("kind")
        && !matches!(kind.as_str(), "task" | "folder" | "project")
    {
        return Err(UsageError("invalid kind".into()));
    }
    if let Some(status) = flags
        .get("status")
        .or_else(|| (action == "status").then(|| &args[1]))
    {
        super::status(status)?;
    }
    Ok(Command {
        action,
        args,
        flags,
    })
}
