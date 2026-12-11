#![forbid(unsafe_code)]

//! Shared Calendar command parsing without ambient environment access.
use noko_google_auth::{env::explicit_access_token, product::GoogleProduct};
use noko_tool_kit::EnvMap;
use serde_json::Value;

pub mod auth;

#[derive(Debug, PartialEq)]
pub enum Command {
    Help,
    Version,
    Auth(String),
    FreeBusy(Value),
    RawApi(String, String, String, Option<Value>),
    Graphql(String, Value),
    Calendars,
    Events(String),
    Event(String, String),
    Create(String, Value),
    Update(String, String, Value),
    Delete(String, String),
}

pub const HELP: &str = "Google Calendar\nUsage: auth login|status|refresh|logout | free-busy JSON | raw-api METHOD PATH ACCESS [JSON] | graphql QUERY [JSON] | calendars | events CALENDAR | event CALENDAR ID | create CALENDAR JSON | update CALENDAR ID JSON | delete CALENDAR ID\nGraphQL inline arguments are rejected; supply arguments as JSON. Selection sets do not filter the response.\nNOKO_GOOGLE_CALENDAR_API_BASE_URL accepts the Google API HTTPS origin or HTTP on a literal loopback IP.\n";

pub fn parse(args: &[String], writer: bool) -> Result<Command, &'static str> {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        [] | ["--help"] | ["-h"] => Ok(Command::Help),
        ["--version"] | ["-V"] => Ok(Command::Version),
        ["auth", action @ ("login" | "status" | "refresh" | "logout")] => {
            Ok(Command::Auth((*action).to_owned()))
        }
        ["free-busy", json] => Ok(Command::FreeBusy(
            serde_json::from_str(json).map_err(|_| "Invalid JSON")?,
        )),
        ["raw-api", method, path, access] => Ok(Command::RawApi(
            (*method).into(),
            (*path).into(),
            (*access).into(),
            None,
        )),
        ["raw-api", method, path, access, json] => Ok(Command::RawApi(
            (*method).into(),
            (*path).into(),
            (*access).into(),
            Some(serde_json::from_str(json).map_err(|_| "Invalid JSON")?),
        )),
        ["graphql", query] | ["graphql", "query", query] => Ok(Command::Graphql(
            (*query).into(),
            Value::Object(Default::default()),
        )),
        ["graphql", "query", query, json] | ["graphql", query, json] => Ok(Command::Graphql(
            (*query).into(),
            serde_json::from_str(json).map_err(|_| "Invalid JSON")?,
        )),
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
