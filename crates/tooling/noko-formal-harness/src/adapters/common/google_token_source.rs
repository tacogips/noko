use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_google_auth::env::{TokenSource, refresh_due, select_token_source};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Common.GoogleTokenSource",
        function: "select",
        kind: AdapterKind::Direct { call: select },
    },
    AdapterEntry {
        module: "Common.GoogleTokenSource",
        function: "refreshDue",
        kind: AdapterKind::Relational {
            call: refresh,
            relation: saturating_nat,
            why: "Nat addition and saturating u64 addition agree for a u64 expiry",
        },
    },
];

fn boolean(args: &Value, key: &str) -> Result<bool, AdapterError> {
    args.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn natural(args: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(
        args.get(key)
            .ok_or_else(|| AdapterError::Decode(key.into()))?,
    )
    .map_err(|_| AdapterError::Decode(key.into()))
}
fn select(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["explicit", "stored", "legacy", "revoked"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let source = select_token_source(
        boolean(args, "explicit")?,
        boolean(args, "stored")?,
        boolean(args, "legacy")?,
        boolean(args, "revoked")?,
    );
    let kind = match source {
        TokenSource::Explicit => "explicit",
        TokenSource::Stored => "stored",
        TokenSource::Legacy => "legacy",
        TokenSource::None => "none",
    };
    Ok(json!({"kind":kind,"fields":{}}))
}
fn refresh(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["now", "expiresAt", "margin"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    Ok(json!(refresh_due(
        natural(args, "now")?,
        natural(args, "expiresAt")?,
        natural(args, "margin")?
    )))
}
fn saturating_nat(args: &Value, actual: &Value, expected: &Value) -> bool {
    ["now", "expiresAt", "margin"]
        .iter()
        .all(|key| natural(args, key).is_ok())
        && actual == expected
}
