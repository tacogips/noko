//! Differential adapters for the Meta policy decisions.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Social.MetaPolicy";
macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    direct!("retryableStatus", retryable_status),
    direct!("verifyPeer", verify_peer),
    AdapterEntry {
        module: MODULE,
        function: "frameAllowed",
        kind: AdapterKind::Relational {
            call: frame_allowed,
            relation: equal,
            why: "The model projects a bounded in-memory frame read to acceptance.",
        },
    },
    direct!("planValid", plan_valid),
    direct!("typedDelete", typed_delete),
    direct!("adsId", ads_id),
    direct!("accountMatchesPath", account_matches_path),
    direct!("queryNameAllowed", query_name_allowed),
    direct!("catalogOps", catalog_ops),
    direct!("catalogMethod", catalog_method),
    AdapterEntry {
        module: MODULE,
        function: "reservedNames",
        kind: AdapterKind::Relational {
            call: reserved_names,
            relation: equal,
            why: "Checks every modeled reserved name against the production query insertion policy.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "retryableError",
        kind: AdapterKind::Relational {
            call: retryable_error,
            relation: equal,
            why: "Constructs a real HTTP transport error and source chain.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "validJsonProjection",
        kind: AdapterKind::Relational {
            call: valid_json_projection,
            relation: equal,
            why: "Materializes a JSON document with the projected object keys and byte length.",
        },
    },
    direct!("sensitiveField", sensitive_field),
    direct!("scrubField", scrub_field),
    direct!("publicTransportUpload", public_transport_upload),
    direct!("pausedBodyAllowed", paused_body_allowed),
    direct!("retryable", retryable),
    AdapterEntry {
        module: MODULE,
        function: "consume",
        kind: AdapterKind::Relational {
            call: consume,
            relation: equal,
            why: "Reconstructs a reachable collection budget using production consume calls.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "cursorAllowed",
        kind: AdapterKind::Relational {
            call: cursor_allowed,
            relation: equal,
            why: "Materializes a URL for the origin and version projection.",
        },
    },
];
fn equal(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}
fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    v[key]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn nat(v: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(&v[key]).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn retryable_status(v: &Value) -> Result<Value, AdapterError> {
    let status =
        u16::try_from(nat(v, "status")?).map_err(|_| AdapterError::Domain("status".into()))?;
    Ok(json!(noko_plugin_meta_read::retryable_status(status)))
}
fn verify_peer(v: &Value) -> Result<Value, AdapterError> {
    let num = |k| -> Result<u32, AdapterError> {
        u32::try_from(nat(v, k)?).map_err(|_| AdapterError::Domain(k.into()))
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let _guard = runtime.enter();
    Ok(json!(
        noko_plugin_meta_trustedhead::formal_hooks::authorized_peer(
            num("local")?,
            num("expected")?,
            num("actual")?
        )
        .is_ok()
    ))
}
fn frame_allowed(v: &Value) -> Result<Value, AdapterError> {
    let size = u32::try_from(nat(v, "size")?).map_err(|_| AdapterError::Domain("size".into()))?;
    let mut frame = size.to_be_bytes().to_vec();
    if size <= 8192 {
        frame.resize(4 + size as usize, 0);
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(
        runtime
            .block_on(noko_plugin_meta_trustedhead::read_frame(
                &mut frame.as_slice()
            ))
            .is_ok()
    ))
}
fn plan_valid(v: &Value) -> Result<Value, AdapterError> {
    let mut plan = noko_plugin_meta_write::MutationPlan::new(
        string(v, "account")?.into(),
        string(v, "operation")?.into(),
        "{}".into(),
        nat(v, "created")?,
    );
    plan.schema =
        u8::try_from(nat(v, "schema")?).map_err(|_| AdapterError::Domain("schema".into()))?;
    if !v["digestMatches"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("digestMatches".into()))?
    {
        plan.digest.clear();
    }
    Ok(json!(
        plan.is_valid(string(v, "confirmation")?, nat(v, "now")?)
    ))
}
fn typed_delete(v: &Value) -> Result<Value, AdapterError> {
    let args = [
        "ads",
        "campaigns",
        "delete",
        "--id",
        string(v, "id")?,
        "--confirm-id",
        string(v, "confirmation")?,
    ]
    .map(str::to_owned);
    Ok(json!(
        noko_plugin_meta_cli_deleter::formal_hooks::typed_delete(&args).is_ok()
    ))
}
fn ads_id(v: &Value) -> Result<Value, AdapterError> {
    let args = ["ads", "campaigns", "get", "--id", string(v, "id")?].map(str::to_owned);
    Ok(json!(
        noko_plugin_meta_cli_reader::formal_hooks::ads_path(&args).is_ok()
    ))
}
fn account_matches_path(v: &Value) -> Result<Value, AdapterError> {
    let segment = string(v, "firstSegment")?;
    let path = match noko_plugin_meta_core::GraphPath::parse(segment) {
        Ok(path) => path,
        Err(_) => return Ok(json!(false)),
    };
    Ok(json!(
        noko_plugin_meta_cli_writer::formal_hooks::account_matches_path(
            string(v, "account")?,
            &path
        )
    ))
}

fn query_name_allowed(v: &Value) -> Result<Value, AdapterError> {
    let mut query = noko_plugin_meta_core::GraphQuery::default();
    let existing = v["existing"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("existing".into()))?;
    for name in existing {
        let name = name
            .as_str()
            .ok_or_else(|| AdapterError::Decode("existing".into()))?;
        if query.insert(name, "x").is_err() {
            return Err(AdapterError::Domain("invalid existing query".into()));
        }
    }
    Ok(json!(query.insert(string(v, "name")?, "x").is_ok()))
}
fn catalog_ops(v: &Value) -> Result<Value, AdapterError> {
    let ops = match string(v, "tier")? {
        "reader" => noko_plugin_meta_catalog::reader_ops(),
        "writer" => noko_plugin_meta_catalog::writer_ops(),
        "deleter" => noko_plugin_meta_catalog::deleter_ops(),
        _ => return Ok(json!([])),
    };
    Ok(json!(ops.iter().map(|op| op.id).collect::<Vec<_>>()))
}

fn scrub_field(v: &Value) -> Result<Value, AdapterError> {
    let name = string(v, "name")?;
    let mut object = serde_json::Map::new();
    object.insert(name.to_owned(), json!(string(v, "value")?));
    let sanitized = noko_plugin_meta_core::sanitize_json(&Value::Object(object), "")
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    Ok(sanitized[name].clone())
}
fn sensitive_field(v: &Value) -> Result<Value, AdapterError> {
    let input = json!({"name": string(v, "name")?, "value": "marker"});
    Ok(json!(scrub_field(&input)? == "[REDACTED]"))
}
fn public_transport_upload(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_meta_write::upload::public_transport_upload().is_ok()
    ))
}
fn paused_body_allowed(v: &Value) -> Result<Value, AdapterError> {
    let valid = v["valid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("valid".into()))?;
    let fields = v["fields"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("fields".into()))?;
    let mut pairs = Vec::new();
    for pair in fields {
        let pair = pair
            .as_array()
            .ok_or_else(|| AdapterError::Decode("pair".into()))?;
        if pair.len() != 2 {
            return Err(AdapterError::Decode("pair".into()));
        }
        let key = pair[0]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("key".into()))?;
        let value = pair[1]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("value".into()))?;
        pairs.push(format!("{}:{}", json!(key), json!(value)));
    }
    let body = if valid {
        format!("{{{}}}", pairs.join(","))
    } else {
        "{".to_owned()
    };
    Ok(json!(
        noko_plugin_meta_write::classify_paused_body(body.as_bytes())
            != noko_plugin_meta_write::RiskLevel::Denied
    ))
}
fn retryable(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_meta_read::{Cause, Stage};
    let stage = match string(v, "stage")? {
        "dns" => Stage::Dns,
        "connect" => Stage::Connect,
        "tls" => Stage::Tls,
        "requestWriting" => Stage::RequestWriting,
        "responseReading" => Stage::ResponseReading,
        "other" => Stage::Other,
        _ => return Err(AdapterError::Decode("stage".into())),
    };
    let cause = match string(v, "cause")? {
        "timeout" => Cause::Timeout,
        "offline" => Cause::Offline,
        "connectionRefused" => Cause::ConnectionRefused,
        "reset" => Cause::Reset,
        "other" => Cause::Other,
        _ => return Err(AdapterError::Decode("cause".into())),
    };
    Ok(json!(noko_plugin_meta_read::retryable(stage, cause)))
}
fn cursor_allowed(v: &Value) -> Result<Value, AdapterError> {
    let bit = |key: &str| {
        v[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let scheme = if bit("https")? { "https" } else { "http" };
    let host = if bit("hostMatches")? {
        "graph.facebook.com"
    } else {
        "other.example"
    };
    let port = if bit("noPort")? { "" } else { ":444" };
    let user = if bit("noUserInfo")? { "" } else { "user@" };
    let fragment = if bit("noFragment")? { "" } else { "#x" };
    let version = if bit("versionMatches")? {
        "v21.0"
    } else {
        "v20.0"
    };
    let url = format!("{scheme}://{user}{host}{port}/{version}/123{fragment}");
    Ok(json!(
        noko_plugin_meta_read::cursor_from_next(&url, "graph.facebook.com", "v21.0").is_ok()
    ))
}

fn consume(v: &Value) -> Result<Value, AdapterError> {
    let num = |key| -> Result<usize, AdapterError> {
        usize::try_from(nat(v, key)?).map_err(|_| AdapterError::Domain(key.into()))
    };
    let (pages, items, bytes) = (num("pages")?, num("items")?, num("bytes")?);
    let (max_pages, max_items, max_bytes) = (num("maxPages")?, num("maxItems")?, num("maxBytes")?);
    let (add_items, add_bytes) = (num("addItems")?, num("addBytes")?);
    let mut budget = noko_plugin_meta_read::CollectionBudget::new(max_pages, max_items, max_bytes);
    if pages == 0 && (items != 0 || bytes != 0) {
        return Err(AdapterError::Domain("unreachable budget".into()));
    }
    if pages > 0 {
        budget
            .consume(items, bytes)
            .map_err(|e| AdapterError::Domain(e.into()))?;
        for _ in 1..pages {
            budget
                .consume(0, 0)
                .map_err(|e| AdapterError::Domain(e.into()))?;
        }
    }
    if budget.consume(add_items, add_bytes).is_err() {
        return Ok(Value::Null);
    }
    Ok(
        json!({"pages":(pages+1).to_string(),"items":(items+add_items).to_string(),"bytes":(bytes+add_bytes).to_string(),"maxPages":max_pages.to_string(),"maxItems":max_items.to_string(),"maxBytes":max_bytes.to_string()}),
    )
}

fn catalog_method(v: &Value) -> Result<Value, AdapterError> {
    let ops = match string(v, "tier")? {
        "reader" => noko_plugin_meta_catalog::reader_ops(),
        "writer" => noko_plugin_meta_catalog::writer_ops(),
        "deleter" => noko_plugin_meta_catalog::deleter_ops(),
        _ => return Ok(Value::Null),
    };
    let method = ops.first().map(|op| op.method);
    if ops.iter().any(|op| Some(op.method) != method) {
        return Err(AdapterError::Domain("mixed catalog methods".into()));
    }
    Ok(json!(method))
}
fn reserved_names(_: &Value) -> Result<Value, AdapterError> {
    let candidates = [
        "access_token",
        "appsecret_proof",
        "client_secret",
        "apikey",
        "code",
        "signed_request",
        "input_token",
        "method",
    ];
    Ok(json!(
        candidates
            .into_iter()
            .filter(|name| noko_plugin_meta_core::GraphQuery::default()
                .insert(name, "x")
                .is_err())
            .collect::<Vec<_>>()
    ))
}
#[derive(Debug)]
struct ErrorLink(Box<dyn std::error::Error + Send + Sync>);
impl std::fmt::Display for ErrorLink {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("linked source")
    }
}
impl std::error::Error for ErrorLink {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(self.0.as_ref())
    }
}
fn retryable_error(v: &Value) -> Result<Value, AdapterError> {
    let transport = v["isTransport"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isTransport".into()))?;
    let stage = match string(v, "stage")? {
        "dns" => noko_httpx::Stage::Dns,
        "connect" => noko_httpx::Stage::Connect,
        "tls" => noko_httpx::Stage::Tls,
        "requestWriting" => noko_httpx::Stage::RequestWriting,
        "responseReading" => noko_httpx::Stage::Response,
        "other" => noko_httpx::Stage::None,
        _ => return Err(AdapterError::Decode("stage".into())),
    };
    let causes = v["causes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("causes".into()))?;
    let mut next: Option<Box<dyn std::error::Error + Send + Sync>> = None;
    for cause in causes.iter().rev() {
        let kind = match cause.as_str() {
            Some("timeout") => std::io::ErrorKind::TimedOut,
            Some("offline") => std::io::ErrorKind::NetworkUnreachable,
            Some("connectionRefused") => std::io::ErrorKind::ConnectionRefused,
            Some("reset") => std::io::ErrorKind::ConnectionReset,
            Some("other") => std::io::ErrorKind::Other,
            _ => return Err(AdapterError::Decode("cause".into())),
        };
        next = Some(Box::new(std::io::Error::new(
            kind,
            ErrorLink(next.unwrap_or_else(|| Box::new(std::io::Error::other("end")))),
        )));
    }
    let error = if transport {
        noko_httpx::HttpxError::Transport {
            failure: noko_httpx::DispatchFailure {
                stage,
                last_stage: stage,
                bytes_written: false,
                reused_conn: false,
                status: None,
            },
            source: next.unwrap_or_else(|| Box::new(std::io::Error::other("end"))),
        }
    } else {
        noko_httpx::HttpxError::Cancelled
    };
    Ok(json!(noko_plugin_meta_read::formal_hooks::retryable_error(
        &error
    )))
}
fn valid_json_projection(v: &Value) -> Result<Value, AdapterError> {
    let valid = v["syntaxValid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("syntaxValid".into()))?;
    let count = usize::try_from(nat(v, "byteCount")?)
        .map_err(|_| AdapterError::Domain("byteCount".into()))?;
    if count > 4_194_305 {
        return Err(AdapterError::Domain("byteCount".into()));
    }
    let groups = v["objectKeys"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("objectKeys".into()))?;
    let mut nested: Option<String> = None;
    for group in groups.iter().rev() {
        let keys = group
            .as_array()
            .ok_or_else(|| AdapterError::Decode("objectKeys".into()))?;
        let mut pairs = Vec::new();
        for (index, key) in keys.iter().enumerate() {
            let value = if index == 0 {
                nested.take().unwrap_or_else(|| "null".into())
            } else {
                "null".into()
            };
            pairs.push(format!(
                "{}:{}",
                json!(
                    key.as_str()
                        .ok_or_else(|| AdapterError::Decode("key".into()))?
                ),
                value
            ));
        }
        if let Some(child) = nested.take() {
            pairs.push(format!("\"__child\":{child}"));
        }
        nested = Some(format!("{{{}}}", pairs.join(",")));
    }
    let mut body = if !valid {
        if !groups.is_empty() {
            return Err(AdapterError::Domain("malformed key projection".into()));
        }
        "[".to_owned()
    } else {
        nested.unwrap_or_else(|| "[]".into())
    };
    if body.len() > count {
        return Err(AdapterError::Domain("byteCount too small".into()));
    }
    body.extend(std::iter::repeat_n(' ', count - body.len()));
    Ok(json!(
        noko_plugin_meta_core::validate_json(body.as_bytes()).is_ok()
    ))
}
