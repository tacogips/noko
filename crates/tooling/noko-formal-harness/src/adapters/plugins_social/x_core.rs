//! Differential checks for X core encoding and validation.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Social.XCore";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "scanMutation",
        kind: AdapterKind::Relational {
            call: scan_mutation,
            relation: scan_relation,
            why: "The runtime accepts only one operation and rejects trailing operations; the model conservatively classifies the whole document.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "oauthBaseString",
        kind: AdapterKind::Direct {
            call: oauth_base_string,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "memoryProjection",
        kind: AdapterKind::Direct {
            call: memory_projection,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "encodeRequestQuery",
        kind: AdapterKind::Direct {
            call: encode_request_query,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "percentEncode",
        kind: AdapterKind::Direct {
            call: percent_encode,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "validUserId",
        kind: AdapterKind::Direct {
            call: valid_user_id,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "envAllowed",
        kind: AdapterKind::Direct { call: env_allowed },
    },
];
fn field<'a>(value: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    value[key]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn percent_encode(value: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_x_core::auth::percent_encode(field(
        value, "input"
    )?)))
}
fn valid_user_id(value: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_x_core::memory::UserMetadata::new(
            field(value, "id")?.into(),
            "user".into(),
            None
        )
        .is_ok()
    ))
}
fn env_allowed(value: &Value) -> Result<Value, AdapterError> {
    let mut env = noko_plugin_x_core::env::EnvMap::new();
    for key in ["primary", "legacy"] {
        match &value[key] {
            Value::Null => (),
            Value::String(v) => {
                env.insert(key.to_owned(), v.clone());
            }
            _ => return Err(AdapterError::Decode(key.into())),
        }
    }
    Ok(json!(
        noko_plugin_x_core::env::resolve(&env, "primary", &["legacy"]).is_ok()
    ))
}

fn encode_request_query(value: &Value) -> Result<Value, AdapterError> {
    let pairs: Vec<(String, String)> = serde_json::from_value(value["parameters"].clone())
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let refs: Vec<(&str, &str)> = pairs
        .iter()
        .map(|(name, value)| (name.as_str(), value.as_str()))
        .collect();
    Ok(json!(noko_plugin_x_core::auth::encode_request_query(&refs)))
}

fn memory_projection(value: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_x_core::memory::{UserMemory, UserMetadata};
    let known: Vec<String> = serde_json::from_value(value["known"].clone())
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let candidates: Vec<String> = serde_json::from_value(value["candidates"].clone())
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    if known.len() > 100 {
        return Err(AdapterError::Domain("known".into()));
    }
    let rows: Vec<Value> = known
        .iter()
        .map(|id| json!({"id": id, "username": "u"}))
        .collect();
    let mut memory = UserMemory::from_json(
        &serde_json::to_string(&rows).map_err(|error| AdapterError::Decode(error.to_string()))?,
    )
    .map_err(|error| AdapterError::Domain(error.to_string()))?;
    let capacity = memory.lookup_capacity();
    let unknown = memory
        .unknown_ids(candidates.iter().map(String::as_str))
        .ok()
        .map(|ids| ids.into_iter().map(str::to_owned).collect::<Vec<_>>());
    for id in candidates {
        if let Ok(user) = UserMetadata::new(id, "u".into(), None) {
            memory.remember(user);
        }
    }
    let delta: Vec<&str> = memory.delta().map(UserMetadata::id).collect();
    Ok(json!({"capacity": capacity.to_string(), "unknown": unknown, "delta": delta}))
}

fn oauth_base_string(value: &Value) -> Result<Value, AdapterError> {
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    use noko_plugin_x_core::auth::{oauth1_signature, percent_encode};
    let method = field(value, "method")?;
    if !method.is_ascii() {
        return Err(AdapterError::Domain("method must be ASCII".into()));
    }
    let uri = field(value, "uri")?;
    let pairs: Vec<(String, String)> = serde_json::from_value(value["parameters"].clone())
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let refs: Vec<(&str, &str)> = pairs
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let mut encoded: Vec<(String, String)> = refs
        .iter()
        .filter(|(k, _)| *k != "oauth_signature")
        .map(|(k, v)| (percent_encode(k), percent_encode(v)))
        .collect();
    encoded.sort_unstable();
    let normalized = encoded
        .iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("&");
    let base = format!(
        "{}&{}&{}",
        method.to_ascii_uppercase(),
        percent_encode(uri),
        percent_encode(&normalized)
    );
    let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, b"&");
    let expected = STANDARD.encode(ring::hmac::sign(&key, base.as_bytes()).as_ref());
    if oauth1_signature(method, uri, &refs, "", "") != expected {
        return Err(AdapterError::Domain(
            "OAuth signature disagrees with base string".into(),
        ));
    }
    Ok(json!(base))
}

fn scan_mutation(value: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_x_core::gqlscan::{OperationKind, scan};
    Ok(match scan(field(value, "document")?) {
        Ok(kind) => json!({"mutation": kind == OperationKind::Mutation}),
        Err(error) => json!({"error": error}),
    })
}

fn scan_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual.get("mutation") == Some(expected)
        || actual["error"] == "multiple operations or trailing tokens"
}
