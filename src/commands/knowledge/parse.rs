use super::{Command, UsageError};
use noko_cliargs::{Scanner, Token};
use std::collections::BTreeMap;

pub(super) fn parse(argv: &[String]) -> Result<Command, UsageError> {
    let mut scan = Scanner::new(argv);
    let action = match scan.next_token() {
        Some(Token::Positional(value)) => value,
        _ => return Err(UsageError("expected knowledge subcommand".into())),
    };
    let mut args = Vec::new();
    let mut flags = BTreeMap::new();
    let mut tags = Vec::new();
    while let Some(token) = scan.next_token() {
        match token {
            Token::Positional(value) => args.push(value),
            Token::LongFlag(flag) => {
                let value = if flag == "stdin" {
                    "true".into()
                } else {
                    scan.consume_value(true)
                        .map_err(|_| UsageError(format!("missing value for --{flag}")))?
                };
                if flag == "tag" {
                    tags.push(value);
                } else if flags.insert(flag.clone(), value).is_some() {
                    return Err(UsageError(format!("duplicate option --{flag}")));
                }
            }
            _ => return Err(UsageError("invalid knowledge arguments".into())),
        }
    }
    let allowed: &[&str] = match action.as_str() {
        "add" => &["library", "notebook", "file", "stdin", "topic"],
        "show" => &["output"],
        "list" => &["library", "notebook", "topic", "category", "output"],
        "search" => &["topic", "class", "limit", "output"],
        "link" => &[],
        "attach" => &["file", "media-type"],
        "update" => &["file", "stdin", "expected-revision"],
        _ => return Err(UsageError("unknown knowledge subcommand".into())),
    };
    let has = |name: &str| flags.contains_key(name);
    let valid = match action.as_str() {
        "add" => {
            args.is_empty() && has("library") && has("notebook") && (has("file") ^ has("stdin"))
        }
        "show" | "attach" => args.len() == 1 && (action != "attach" || has("file")),
        "list" => args.is_empty(),
        "search" => args.len() == 1,
        "link" => args.len() == 2,
        "update" => {
            args.len() == 1
                && (has("file") ^ has("stdin"))
                && flags
                    .get("expected-revision")
                    .is_some_and(|v| v.parse::<u64>().is_ok())
        }
        _ => false,
    };
    if !valid
        || flags.keys().any(|k| !allowed.contains(&k.as_str()))
        || (!tags.is_empty() && action != "add")
        || !matches!(
            flags.get("output").map(String::as_str),
            None | Some("text" | "json")
        )
        || !matches!(
            flags.get("category").map(String::as_str),
            None | Some("knowledge" | "chat-log")
        )
        || flags
            .get("limit")
            .is_some_and(|v| v.parse::<usize>().is_err())
        || tags.iter().any(|tag| {
            tag.starts_with("chat-log:")
                || !tag
                    .split_once(':')
                    .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty())
        })
    {
        return Err(UsageError("invalid knowledge arguments".into()));
    }
    Ok(Command {
        action,
        args,
        flags,
        tags,
    })
}
