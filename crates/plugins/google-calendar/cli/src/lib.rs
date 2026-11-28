#![forbid(unsafe_code)]

//! Shared Calendar command parsing without ambient environment access.
use noko_google_auth::{env::explicit_access_token, product::GoogleProduct};
use noko_tool_kit::EnvMap;
use serde_json::Value;

#[derive(Debug, PartialEq)]
pub enum Command {
    Help,
    Version,
    Calendars,
    Events(String),
    Event(String, String),
    Create(String, Value),
    Update(String, String, Value),
    Delete(String, String),
}

pub const HELP: &str = "Google Calendar\nUsage: calendars | events CALENDAR | event CALENDAR ID | create CALENDAR JSON | update CALENDAR ID JSON | delete CALENDAR ID\n";

pub fn parse(args: &[String], writer: bool) -> Result<Command, &'static str> {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        [] | ["--help"] | ["-h"] => Ok(Command::Help),
        ["--version"] | ["-V"] => Ok(Command::Version),
        ["calendars"] => Ok(Command::Calendars),
        ["events", calendar] => Ok(Command::Events((*calendar).to_owned())),
        ["event", calendar, id] => Ok(Command::Event((*calendar).to_owned(), (*id).to_owned())),
        ["create", calendar, json] if writer => Ok(Command::Create(
            (*calendar).to_owned(),
            serde_json::from_str(json).map_err(|_| "Invalid JSON")?,
        )),
        ["update", calendar, id, json] if writer => Ok(Command::Update(
            (*calendar).to_owned(),
            (*id).to_owned(),
            serde_json::from_str(json).map_err(|_| "Invalid JSON")?,
        )),
        ["delete", calendar, id] if writer => {
            Ok(Command::Delete((*calendar).to_owned(), (*id).to_owned()))
        }
        _ => Err("Invalid command"),
    }
}

pub fn access_token(env: &EnvMap) -> Result<&str, &'static str> {
    explicit_access_token(env, GoogleProduct::Calendar, None)
        .map_err(|_| "Invalid credentials")?
        .filter(|token| !token.is_empty())
        .ok_or("Authentication required")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reader_rejects_mutation() {
        let args = vec!["delete".into(), "calendar".into(), "event".into()];
        assert!(parse(&args, false).is_err());
        assert!(matches!(parse(&args, true), Ok(Command::Delete(..))));
        assert!(!HELP.to_ascii_lowercase().contains("gateway"));
    }
}
