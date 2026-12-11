use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use chrono::{TimeZone, Utc};
use noko_graphql::Scope;
use noko_server::api_keys::{ApiKeyRecord, GrantActivation, KeyPurpose};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.ApiKeyAdmission",
        function: "KeyRecord.effectiveActivation",
        kind: AdapterKind::Direct {
            call: effective_activation,
        },
    },
    AdapterEntry {
        module: "Services.ApiKeyAdmission",
        function: "KeyRecord.scope",
        kind: AdapterKind::Direct { call: scope },
    },
    AdapterEntry {
        module: "Services.ApiKeyAdmission",
        function: "admitKey",
        kind: AdapterKind::Relational {
            call: admit_key,
            relation: same_boolean,
            why: "Seconds become UTC timestamps; issue, optional revocation and a valid persisted worker fixture drive store verification. Invalid requests map to false. Provisional and independently revoked activation cannot be issued.",
        },
    },
];

fn key(args: &Value) -> Result<ApiKeyRecord, AdapterError> {
    let value = args
        .get("key")
        .ok_or_else(|| AdapterError::Decode("key".into()))?;
    let activation = match value.get("activation") {
        Some(Value::Null) => None,
        Some(v) => Some(match v.get("kind").and_then(Value::as_str) {
            Some("active") => GrantActivation::Active,
            Some("provisional") => GrantActivation::Provisional,
            Some("revoked") => GrantActivation::Revoked,
            _ => return Err(AdapterError::Decode("activation".into())),
        }),
        None => return Err(AdapterError::Decode("activation".into())),
    };
    let scope = match value.get("persistedScope") {
        Some(Value::Null) => Scope::Read,
        Some(v) => match v.get("kind").and_then(Value::as_str) {
            Some("read") => Scope::Read,
            Some("operate") => Scope::Operate,
            Some("admin") => Scope::Admin,
            _ => return Err(AdapterError::Decode("scope".into())),
        },
        None => return Err(AdapterError::Decode("scope".into())),
    };
    let revoked = value
        .get("explicitlyRevoked")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("explicitlyRevoked".into()))?;
    let epoch = Utc
        .timestamp_opt(0, 0)
        .single()
        .ok_or_else(|| AdapterError::Domain("epoch".into()))?;
    Ok(ApiKeyRecord {
        id: String::new(),
        name: String::new(),
        purpose: KeyPurpose::Client,
        worker_id: None,
        created_at: epoch,
        expires_at: None,
        revoked_at: revoked.then_some(epoch),
        scope,
        last_used_at: None,
        activation,
        pairing: None,
    })
}
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn effective_activation(args: &Value) -> Result<Value, AdapterError> {
    Ok(variant(match key(args)?.effective_activation() {
        GrantActivation::Active => "active",
        GrantActivation::Provisional => "provisional",
        GrantActivation::Revoked => "revoked",
    }))
}
fn scope(args: &Value) -> Result<Value, AdapterError> {
    let scope = args
        .pointer("/key/persistedScope")
        .ok_or_else(|| AdapterError::Decode("scope".into()))?;
    let stored = if scope.is_null() {
        Value::Null
    } else {
        json!(
            scope
                .get("kind")
                .and_then(Value::as_str)
                .ok_or_else(|| AdapterError::Decode("scope".into()))?
        )
    };
    let record: ApiKeyRecord = serde_json::from_value(json!({
        "id":"id", "name":"name", "purpose":"client", "workerID":null,
        "createdAt":"1970-01-01T00:00:00Z", "scope":stored
    }))
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(variant(match record.scope {
        Scope::Read => "read",
        Scope::Operate => "operate",
        Scope::Admin => "admin",
    }))
}

fn same_boolean(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn admit_key(args: &Value) -> Result<Value, AdapterError> {
    use noko_server::api_keys::{ApiKeyError, ApiKeyIssue, ApiKeyStore};
    let key = &args["key"];
    let request = &args["request"];
    if !key["activation"].is_null()
        && key.pointer("/activation/kind").and_then(Value::as_str) != Some("active")
    {
        return Err(AdapterError::Domain(
            "store cannot issue provisional or independently revoked activation".into(),
        ));
    }
    let purpose = |v: &Value| match v.pointer("/purpose/kind").and_then(Value::as_str) {
        Some("client") => Ok(KeyPurpose::Client),
        Some("worker") => Ok(KeyPurpose::Worker),
        _ => Err(AdapterError::Decode("purpose".into())),
    };
    let key_purpose = purpose(key)?;
    let request_purpose = purpose(request)?;
    let key_worker = key["workerId"].as_str();
    let request_worker = request["workerId"].as_str();
    if (key_purpose == KeyPurpose::Client && key_worker.is_some())
        || (key_purpose == KeyPurpose::Worker && key_worker.is_none())
    {
        return Err(AdapterError::Domain(
            "invalid persisted worker binding".into(),
        ));
    }
    let parse = |v: &Value| -> Result<chrono::DateTime<Utc>, AdapterError> {
        let seconds = v
            .as_str()
            .and_then(|s| s.parse::<i64>().ok())
            .filter(|s| *s >= 0)
            .ok_or_else(|| AdapterError::Decode("seconds".into()))?;
        Utc.timestamp_opt(seconds, 0)
            .single()
            .ok_or_else(|| AdapterError::Domain("timestamp".into()))
    };
    let expiry = if key["expiresAt"].is_null() {
        None
    } else {
        Some(parse(&key["expiresAt"])?)
    };
    let now = parse(&request["now"])?;
    let matches = request["digestMatches"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("digestMatches".into()))?;
    let home = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let home_path = home
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = ApiKeyStore::new(&home_path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let issued = store
        .issue(
            ApiKeyIssue {
                name: "formal".into(),
                purpose: KeyPurpose::Client,
                worker_id: None,
                scope: Scope::Read,
                expires_at: expiry,
            },
            Utc.timestamp_opt(-1, 0)
                .single()
                .ok_or_else(|| AdapterError::Domain("epoch".into()))?,
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if key_purpose == KeyPurpose::Worker {
        // Ordinary issuance only supports clients; construct a valid persisted worker
        // record while retaining the store-generated digest and token.
        let file = home_path.join(".noko/nokoapp/api-auth/api-keys.json");
        let mut state: Value = serde_json::from_slice(
            &std::fs::read(&file).map_err(|e| AdapterError::Rust(e.to_string()))?,
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
        state["keys"][0]["record"]["purpose"] = json!("worker");
        state["keys"][0]["record"]["workerID"] = json!(key_worker);
        std::fs::write(
            file,
            serde_json::to_vec(&state).map_err(|e| AdapterError::Rust(e.to_string()))?,
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    if key["explicitlyRevoked"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("explicitlyRevoked".into()))?
    {
        store
            .revoke(&issued.record.id, now)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let mut other_token = issued.token.clone();
    let replacement = if other_token.ends_with('A') { "B" } else { "A" };
    other_token.pop();
    other_token.push_str(replacement);
    let token = if matches {
        issued.token.as_str()
    } else {
        other_token.as_str()
    };
    let admitted = match store.verify(token, request_purpose, request_worker, now) {
        Ok(record) => record.is_some(),
        Err(ApiKeyError::InvalidRequest) => false,
        Err(error) => return Err(AdapterError::Rust(error.to_string())),
    };
    Ok(json!(admitted))
}
