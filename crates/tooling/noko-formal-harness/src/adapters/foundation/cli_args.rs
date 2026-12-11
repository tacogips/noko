use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_cliargs::{
    CliArgsError, RemoteSelector, Scanner, Token, classify_arg, scan_all, validate_remote_selector,
};
use serde_json::{Value, json};

macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: "Foundation.CliArgs",
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! helper {
    ($name:literal, $cover:literal) => {
        AdapterEntry {
            module: "Foundation.CliArgs",
            function: $name,
            kind: AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $cover }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    helper!("classifyChars", "classifyArg"),
    helper!("splitEquals", "classifyArg"),
    direct!("consumeValue", consume),
    direct!("validateRemoteSelector", remote),
    direct!("scanAll", scan),
    helper!("scanList", "scanAll"),
    helper!("scanFrom", "scanAll"),
    direct!("nextToken", next),
    direct!("classifyArg", classify),
    direct!("isHelpToken", help),
    helper!("startsDash", "consumeValue"),
];
fn err(key: &str) -> AdapterError {
    AdapterError::Decode(key.into())
}
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v.get(k).and_then(Value::as_str).ok_or_else(|| err(k))
}
fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    v.get(k).and_then(Value::as_bool).ok_or_else(|| err(k))
}
fn strings(v: &Value) -> Result<Vec<String>, AdapterError> {
    serde_json::from_value(v.clone()).map_err(|_| err("args"))
}
fn token(t: Token) -> Value {
    match t {
        Token::LongFlag(name) => json!({"kind":"longFlag","fields":{"name":name}}),
        Token::ShortFlag(name) => json!({"kind":"shortFlag","fields":{"name":name}}),
        Token::AttachedValue { flag, value } => {
            json!({"kind":"attachedValue","fields":{"flag":flag,"value":value}})
        }
        Token::Terminator => json!({"kind":"terminator","fields":{}}),
        Token::Positional(value) => json!({"kind":"positional","fields":{"value":value}}),
    }
}
fn classify(v: &Value) -> Result<Value, AdapterError> {
    Ok(token(classify_arg(string(v, "arg")?)))
}
fn help(v: &Value) -> Result<Value, AdapterError> {
    let t = v.get("token").ok_or_else(|| err("token"))?;
    let f = t.get("fields").ok_or_else(|| err("fields"))?;
    let t = match string(t, "kind")? {
        "longFlag" => Token::LongFlag(string(f, "name")?.into()),
        "shortFlag" => Token::ShortFlag(string(f, "name")?.into()),
        "attachedValue" => Token::AttachedValue {
            flag: string(f, "flag")?.into(),
            value: string(f, "value")?.into(),
        },
        "terminator" => Token::Terminator,
        "positional" => Token::Positional(string(f, "value")?.into()),
        _ => return Err(err("kind")),
    };
    Ok(json!(t.is_help_token()))
}
fn scan(v: &Value) -> Result<Value, AdapterError> {
    let a = strings(v.get("args").ok_or_else(|| err("args"))?)?;
    Ok(json!(
        scan_all(&a).into_iter().map(token).collect::<Vec<_>>()
    ))
}
fn state(v: &Value) -> Result<(Vec<String>, bool), AdapterError> {
    let s = v.get("st").ok_or_else(|| err("st"))?;
    Ok((
        strings(s.get("args").ok_or_else(|| err("args"))?)?,
        boolean(s, "afterTerminator")?,
    ))
}
fn next(v: &Value) -> Result<Value, AdapterError> {
    let (args, after) = state(v)?;
    let mut replay = Vec::new();
    if after {
        replay.push("--".to_owned());
    }
    replay.extend(args.clone());
    let mut scanner = Scanner::new(&replay);
    if after {
        scanner.next_token();
    }
    Ok(match scanner.next_token() {
        None => Value::Null,
        Some(t) => {
            // Scanner does not expose its terminator flag, and an empty or purely
            // positional remainder cannot distinguish its value via peek().
            // Derive only that flag from the initial state and returned token.
            let a = after || t == Token::Terminator;
            json!([token(t),{"args":scanner.clone().rest(),"afterTerminator":a}])
        }
    })
}
fn consume(v: &Value) -> Result<Value, AdapterError> {
    let (args, after) = state(v)?;
    let mut replay = Vec::new();
    if after {
        replay.push("--".to_owned());
    }
    replay.extend(args.clone());
    let mut scanner = Scanner::new(&replay);
    if after {
        scanner.next_token();
    }
    Ok(
        match scanner.consume_value(boolean(v, "rejectLeadingDash")?) {
            // consume_value does not interpret terminators, and Scanner does
            // not expose its flag; it remains the replayed initial state.
            Ok(value) => {
                json!({"ok":[value,{"args":scanner.clone().rest(),"afterTerminator":after}]})
            }
            Err(CliArgsError::MissingValue) => json!({"error":"missingValue"}),
            Err(CliArgsError::LeadingDashValue(_)) => json!({"error":"leadingDashValue"}),
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        },
    )
}
fn remote(v: &Value) -> Result<Value, AdapterError> {
    let r = v.get("remote").ok_or_else(|| err("remote"))?;
    let remote = if r.is_null() {
        None
    } else {
        Some(r.as_str().ok_or_else(|| err("remote"))?)
    };
    Ok(
        match validate_remote_selector(remote, boolean(v, "allRemotes")?) {
            Ok(RemoteSelector::Local) => json!({"ok":{"kind":"localHost","fields":{}}}),
            Ok(RemoteSelector::AllRemotes) => json!({"ok":{"kind":"allRemotes","fields":{}}}),
            Ok(RemoteSelector::Named(name)) => {
                json!({"ok":{"kind":"named","fields":{"name":name}}})
            }
            Err(CliArgsError::RemoteMutuallyExclusive) => json!({"error":"mutuallyExclusive"}),
            Err(CliArgsError::RemoteEmptyName) => json!({"error":"emptyName"}),
            Err(CliArgsError::RemoteWildcardRejected) => json!({"error":"wildcardRejected"}),
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        },
    )
}
