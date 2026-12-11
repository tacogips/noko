//! Differential projections of TikTok Business policy.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};
const MODULE: &str = "Plugins.Social.TikTok";
macro_rules! entry {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! projection {
    ($name:literal, $call:ident, $why:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Relational {
                call: $call,
                relation: projected_decision_matches,
                why: $why,
            },
        }
    };
}
fn projected_decision_matches(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("allowsHttpRetry", allows_http_retry),
    entry!("backoff", backoff),
    projection!(
        "duplicateKeysValid",
        duplicate_keys_valid,
        "Constructs JSON object syntax from decoded keys, including an escaped duplicate."
    ),
    projection!(
        "requiredKeys",
        required_keys,
        "Materializes an object from the projected keys."
    ),
    projection!(
        "profileAllowed",
        profile_allowed,
        "Materializes a profile and projects capability selection success."
    ),
    projection!(
        "envelopeAccepted",
        envelope_accepted,
        "Constructs a response envelope and projects decode success."
    ),
    projection!(
        "reportDatesValid",
        report_dates_valid,
        "Maps bounded day offsets to dates and an injected clock."
    ),
    entry!("paginationValid", pagination_valid),
    entry!("operationPath", operation_path),
    projection!(
        "writeOperationAllowed",
        write_operation_allowed,
        "Supplies an authorized fixed status update and projects acceptance."
    ),
    projection!(
        "prepareUpdate",
        prepare_update,
        "Materializes a write policy and status update and projects acceptance."
    ),
    projection!(
        "classifyTransport",
        classify_transport,
        "Constructs an HTTP transport failure from the projected stage and cause."
    ),
];
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()))
}
fn bit(v: &Value, k: &str) -> Result<bool, AdapterError> {
    v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()))
}
fn nat(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(&v[k]).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn number(v: &Value, k: &str) -> Result<u32, AdapterError> {
    u32::try_from(nat(v, k)?).map_err(|_| AdapterError::Domain(k.into()))
}
fn strings<'a>(v: &'a Value, k: &str) -> Result<Vec<&'a str>, AdapterError> {
    v[k].as_array()
        .ok_or_else(|| AdapterError::Decode(k.into()))?
        .iter()
        .map(|x| x.as_str().ok_or_else(|| AdapterError::Decode(k.into())))
        .collect()
}
fn allows_http_retry(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_tiktok_core::retry::{self, Mode};
    let mode = if bit(v, "write")? {
        Mode::Write
    } else {
        Mode::SafeRead
    };
    let status =
        u16::try_from(nat(v, "status")?).map_err(|_| AdapterError::Domain("status".into()))?;
    Ok(json!(retry::allows_http_retry(
        mode,
        status,
        number(v, "attempts")?
    )))
}
fn backoff(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_tiktok_core::retry::backoff(number(v, "attempts")?)
            .map(|d| d.as_millis().to_string())
    ))
}
fn duplicate_keys_valid(v: &Value) -> Result<Value, AdapterError> {
    let valid = bit(v, "syntaxValid")?;
    let keys = v["objectKeys"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("objectKeys".into()))?;
    let mut nested = "null".to_owned();
    for group in keys.iter().rev() {
        let keys = group
            .as_array()
            .ok_or_else(|| AdapterError::Decode("objectKeys".into()))?;
        let mut pairs = Vec::new();
        for (i, k) in keys.iter().enumerate() {
            let key = k
                .as_str()
                .ok_or_else(|| AdapterError::Decode("key".into()))?;
            let encoded = if i > 0
                && key == "x"
                && keys[..i]
                    .iter()
                    .any(|previous| previous.as_str() == Some(key))
            {
                r#""\u0078""#.to_owned()
            } else {
                json!(key).to_string()
            };
            pairs.push(format!(
                "{}:{}",
                encoded,
                if i == 0 { nested.as_str() } else { "null" }
            ));
        }
        nested = format!("{{{}}}", pairs.join(","));
    }
    if !valid {
        nested = "{".into();
    }
    Ok(json!(
        noko_plugin_tiktok_core::json::verify_no_duplicate_keys(&nested).is_ok()
    ))
}
fn required_keys(v: &Value) -> Result<Value, AdapterError> {
    let mut obj = serde_json::Map::new();
    for k in strings(v, "keys")? {
        obj.insert(k.into(), Value::Null);
    }
    let value = if bit(v, "isObject")? {
        Value::Object(obj)
    } else {
        Value::Null
    };
    Ok(json!(
        noko_plugin_tiktok_core::json::require_object_keys(&value, &strings(v, "required")?)
            .is_ok()
    ))
}
fn profile_allowed(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_tiktok_core::profile::{Configuration, Profile};
    let profile = Profile {
        id: "profile".into(),
        capability: "reader".into(),
        api_version: "v1.3".into(),
        access_token_environment_variable: "TOKEN".into(),
        advertiser_ids: vec![],
        operations: vec![],
        app_id: None,
        app_secret_environment_variable: None,
    };
    let config = Configuration {
        schema_version: 1,
        profiles: if bit(v, "exists")? {
            vec![profile]
        } else {
            vec![]
        },
    };
    Ok(json!(
        config
            .select(
                "profile",
                if bit(v, "capability")? {
                    "reader"
                } else {
                    "writer"
                }
            )
            .is_ok()
    ))
}
fn envelope_accepted(v: &Value) -> Result<Value, AdapterError> {
    let status =
        u16::try_from(nat(v, "status")?).map_err(|_| AdapterError::Domain("status".into()))?;
    let mut value = json!({});
    if !v["code"].is_null() {
        value["code"] = v["code"].clone();
    }
    if bit(v, "hasData")? {
        value["data"] = Value::Null;
    }
    Ok(json!(
        noko_plugin_tiktok_core::formal_hooks::decode_envelope(status, value)
    ))
}
fn report_dates_valid(v: &Value) -> Result<Value, AdapterError> {
    use chrono::{Duration, NaiveDate};
    let epoch =
        NaiveDate::from_ymd_opt(2026, 1, 1).ok_or_else(|| AdapterError::Domain("epoch".into()))?;
    let date = |k| -> Result<NaiveDate, AdapterError> {
        let days = i64::try_from(nat(v, k)?).map_err(|_| AdapterError::Domain(k.into()))?;
        epoch
            .checked_add_signed(
                Duration::try_days(days).ok_or_else(|| AdapterError::Domain(k.into()))?,
            )
            .ok_or_else(|| AdapterError::Domain(k.into()))
    };
    let now = date("now")?
        .and_hms_opt(12, 0, 0)
        .ok_or_else(|| AdapterError::Domain("now".into()))?
        .and_utc();
    let clock = noko_clock::FakeClock::new(now);
    Ok(json!(
        noko_plugin_tiktok_read::validate_report_dates(date("start")?, date("end")?, &clock)
            .is_ok()
    ))
}
fn pagination_valid(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_tiktok_read::validate_pagination(number(v, "page")?, number(v, "pageSize")?)
            .is_ok()
    ))
}
fn operation_path(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_tiktok_read::operation_path(string(v, "operation")?).ok()
    ))
}
fn write_operation_allowed(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_tiktok_write::{StatusUpdate, WritePolicy, prepare_update};
    let operation = string(v, "operation")?;
    let ops = vec![operation.to_owned()];
    let advertisers = vec!["123".to_owned()];
    let policy = WritePolicy {
        capability: true,
        operations: &ops,
        advertisers: &advertisers,
    };
    let request = StatusUpdate {
        operation,
        advertiser: "123",
        resource_id: "456",
        resource_family: "MANUAL",
        status: "ENABLE",
        confirm_status: Some("ENABLE"),
    };
    Ok(json!(prepare_update(&policy, &request).is_ok()))
}

fn prepare_update(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_tiktok_write::{StatusUpdate, WritePolicy, prepare_update};
    let operations = strings(v, "operations")?
        .into_iter()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    let advertisers = strings(v, "advertisers")?
        .into_iter()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    let policy = WritePolicy {
        capability: bit(v, "capability")?,
        operations: &operations,
        advertisers: &advertisers,
    };
    let request = StatusUpdate {
        operation: string(v, "operation")?,
        advertiser: string(v, "advertiser")?,
        resource_id: string(v, "resourceId")?,
        resource_family: string(v, "resourceFamily")?,
        status: string(v, "status")?,
        confirm_status: v["confirmStatus"].as_str(),
    };
    Ok(json!(prepare_update(&policy, &request).is_ok()))
}

fn classify_transport(v: &Value) -> Result<Value, AdapterError> {
    use noko_httpx::{DispatchFailure, HttpxError, Stage};
    use noko_plugin_tiktok_core::retry::Class;
    let stage = |name: &str| -> Result<Stage, AdapterError> {
        match name {
            "none" => Ok(Stage::None),
            "dns" => Ok(Stage::Dns),
            "connect" => Ok(Stage::Connect),
            "tls" => Ok(Stage::Tls),
            "requestWriting" => Ok(Stage::RequestWriting),
            "requestWritten" => Ok(Stage::RequestWritten),
            "response" => Ok(Stage::Response),
            _ => Err(AdapterError::Decode("stage".into())),
        }
    };
    let kind = match string(v, "cause")? {
        "timeout" => std::io::ErrorKind::TimedOut,
        "offline" => std::io::ErrorKind::NetworkUnreachable,
        "connectionRefused" => std::io::ErrorKind::ConnectionRefused,
        "reset" => std::io::ErrorKind::ConnectionReset,
        "other" => std::io::ErrorKind::Other,
        _ => return Err(AdapterError::Decode("cause".into())),
    };
    let failure = DispatchFailure {
        stage: stage(string(v, "stage")?)?,
        last_stage: stage(string(v, "lastStage")?)?,
        bytes_written: !bit(v, "notDispatched")?,
        reused_conn: false,
        status: None,
    };
    let error = if bit(v, "transport")? {
        HttpxError::Transport {
            failure,
            source: Box::new(std::io::Error::from(kind)),
        }
    } else {
        HttpxError::Cancelled
    };
    let (class, not_dispatched) = noko_plugin_tiktok_core::formal_hooks::classify_transport(&error);
    let class = match class {
        Class::PreDispatchPermanent => "preDispatchPermanent",
        Class::PreDispatchTransient => "preDispatchTransient",
        Class::UnknownTransient => "unknownTransient",
        Class::UnknownPermanent => "unknownPermanent",
    };
    Ok(json!({"class":class,"notDispatched":not_dispatched}))
}
