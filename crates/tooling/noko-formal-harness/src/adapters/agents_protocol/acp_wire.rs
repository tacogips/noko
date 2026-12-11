use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_acp::{
    patch::{Patch, apply_metadata},
    wire::{self, AcpError, Dialect, LineBuffer, RequestId, ResponseOutcome, WireMessage},
};
use serde_json::{Map, Value, json};

macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Protocol.AcpWire",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal, $by:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $by })
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("ErrorCode.value", AdapterKind::Direct { call: code }),
    helper!("applyPatch", "applyMetadata"),
    helper!("validId", "parseMessage"),
    entry!(
        "applyMetadata",
        AdapterKind::Relational {
            call: metadata,
            relation: metadata_relation,
            why: "Lean association lists and Rust JSON maps have different ordering"
        }
    ),
    helper!("hasError", "parseMessage"),
    helper!("ResponseOutcome.errorCode", "parseMessage"),
    helper!("responseOutcome", "parseMessage"),
    helper!("parseObject", "parseMessage"),
    entry!(
        "parseMessage",
        AdapterKind::Relational {
            call: parse,
            relation: supported_wire_domain,
            why: "Compares JSON values with unique, sorted object keys and i64 numbers and IDs"
        }
    ),
    entry!(
        "encodeMessage",
        AdapterKind::Relational {
            call: encode,
            relation: supported_wire_domain,
            why: "Compares messages with unique, sorted object keys and i64 numbers and IDs; malformed errors cannot be encoded by Rust"
        }
    ),
    helper!("frameValid", "feed"),
    helper!("splitLines", "feed"),
    entry!("feed", AdapterKind::Direct { call: feed }),
    helper!("flush", "feed"),
];
fn supported_wire_domain(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn err() -> AdapterError {
    AdapterError::Decode("invalid ACP wire input".into())
}
fn kind(v: &Value) -> Result<&str, AdapterError> {
    v.get("kind").and_then(Value::as_str).ok_or_else(err)
}
fn fields(v: &Value) -> Result<&Value, AdapterError> {
    v.get("fields").ok_or_else(err)
}
fn variant(k: &str, f: Value) -> Value {
    json!({"kind": k, "fields": f})
}
fn dialect(v: &Value) -> Result<Dialect, AdapterError> {
    match kind(v)? {
        "acp" => Ok(Dialect::acp()),
        "codexAppServer" => Ok(Dialect::codex_app_server()),
        _ => Err(err()),
    }
}
fn code(args: &Value) -> Result<Value, AdapterError> {
    use wire::ErrorCode as E;
    let e = match kind(&args["x"])? {
        "parseError" => E::ParseError,
        "invalidRequest" => E::InvalidRequest,
        "methodNotFound" => E::MethodNotFound,
        "invalidParams" => E::InvalidParams,
        "internalError" => E::InternalError,
        "authRequired" => E::AuthRequired,
        "resourceNotFound" => E::ResourceNotFound,
        "unsupportedVersion" => E::UnsupportedVersion,
        "requestCancelled" => E::RequestCancelled,
        _ => return Err(err()),
    };
    Ok(json!(e.value().to_string()))
}
fn pairs(v: &Value) -> Result<Map<String, Value>, AdapterError> {
    let mut m = Map::new();
    for p in v.as_array().ok_or_else(err)? {
        let p = p.as_array().ok_or_else(err)?;
        if p.len() != 2 {
            return Err(err());
        }
        let k = p[0].as_str().ok_or_else(err)?;
        if m.insert(k.into(), p[1].clone()).is_some() {
            return Err(AdapterError::Domain("duplicate metadata key".into()));
        }
    }
    Ok(m)
}
fn metadata(args: &Value) -> Result<Value, AdapterError> {
    let mut old = pairs(&args["old"])?;
    let p = &args["x"];
    let patch = match kind(p)? {
        "unchanged" => Patch::Unchanged,
        "clear" => Patch::Clear,
        "set" => Patch::Set(Value::Object(pairs(&fields(p)?["value"])?)),
        _ => return Err(err()),
    };
    apply_metadata(&mut old, patch);
    Ok(Value::Object(old))
}
fn metadata_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    pairs(expected).is_ok_and(|x| actual == &Value::Object(x))
}
fn id(v: &Value) -> Result<RequestId, AdapterError> {
    let f = fields(v)?;
    match kind(v)? {
        "int" => Ok(RequestId::Int(
            f["n"]
                .as_str()
                .ok_or_else(err)?
                .parse()
                .map_err(|_| err())?,
        )),
        "str" => Ok(RequestId::Str(f["s"].as_str().ok_or_else(err)?.into())),
        _ => Err(err()),
    }
}
fn id_model(i: &RequestId) -> Value {
    match i {
        RequestId::Int(n) => variant("int", json!({"n":n.to_string()})),
        RequestId::Str(s) => variant("str", json!({"s":s})),
    }
}
fn json_value(v: &Value) -> Result<Value, AdapterError> {
    let f = fields(v)?;
    match kind(v)? {
        "null" => Ok(Value::Null),
        "boolean" => Ok(json!(f["value"].as_bool().ok_or_else(err)?)),
        "number" => {
            serde_json::from_str(f["representation"].as_str().ok_or_else(err)?).map_err(|_| err())
        }
        "string" => Ok(json!(f["value"].as_str().ok_or_else(err)?)),
        "array" => Ok(Value::Array(
            f["values"]
                .as_array()
                .ok_or_else(err)?
                .iter()
                .map(json_value)
                .collect::<Result<_, _>>()?,
        )),
        "object" => Ok(Value::Object(json_pairs(&f["fields"])?)),
        _ => Err(err()),
    }
}
fn json_pairs(v: &Value) -> Result<Map<String, Value>, AdapterError> {
    let mut result = Map::new();
    for pair in v.as_array().ok_or_else(err)? {
        let pair = pair.as_array().ok_or_else(err)?;
        if pair.len() != 2 {
            return Err(err());
        }
        let key = pair[0].as_str().ok_or_else(err)?;
        if result.insert(key.into(), json_value(&pair[1])?).is_some() {
            return Err(err());
        }
    }
    Ok(result)
}
fn model_json(v: &Value) -> Value {
    match v {
        Value::Null => variant("null", json!({})),
        Value::Bool(x) => variant("boolean", json!({"value":x})),
        Value::Number(x) => variant("number", json!({"representation":x.to_string()})),
        Value::String(x) => variant("string", json!({"value":x})),
        Value::Array(xs) => variant(
            "array",
            json!({"values":xs.iter().map(model_json).collect::<Vec<_>>()}),
        ),
        Value::Object(xs) => variant(
            "object",
            json!({"fields":xs.iter().map(|(k,v)| json!([k,model_json(v)])).collect::<Vec<_>>()}),
        ),
    }
}
fn params(v: &Value) -> Result<Value, AdapterError> {
    let f = fields(v)?;
    match kind(v)? {
        "object" => Ok(Value::Object(json_pairs(&f["fields"])?)),
        "array" => Ok(Value::Array(
            f["values"]
                .as_array()
                .ok_or_else(err)?
                .iter()
                .map(json_value)
                .collect::<Result<_, _>>()?,
        )),
        _ => Err(err()),
    }
}
fn model_params(v: &Value) -> Result<Value, AdapterError> {
    match v {
        Value::Object(xs) => Ok(variant(
            "object",
            json!({"fields":xs.iter().map(|(k,v)| json!([k,model_json(v)])).collect::<Vec<_>>()}),
        )),
        Value::Array(xs) => Ok(variant(
            "array",
            json!({"values":xs.iter().map(model_json).collect::<Vec<_>>()}),
        )),
        _ => Err(err()),
    }
}
fn error_object(v: &Value) -> Result<AcpError, AdapterError> {
    Ok(AcpError {
        code: v["code"]
            .as_str()
            .ok_or_else(err)?
            .parse()
            .map_err(|_| err())?,
        message: v["message"].as_str().ok_or_else(err)?.into(),
        data: if v["data"].is_null() {
            None
        } else {
            Some(json_value(&v["data"])?)
        },
    })
}
fn model_error(e: &AcpError) -> Value {
    json!({"code":e.code.to_string(),"message":e.message,"data":e.data.as_ref().map(model_json)})
}
fn msg(v: &Value) -> Result<WireMessage, AdapterError> {
    let f = fields(v)?;
    match kind(v)? {
        "request" => Ok(WireMessage::Request {
            id: id(&f["id"])?,
            method: f["method"].as_str().ok_or_else(err)?.into(),
            params: params(&f["params"])?,
        }),
        "notification" => Ok(WireMessage::Notification {
            method: f["method"].as_str().ok_or_else(err)?.into(),
            params: params(&f["params"])?,
        }),
        "response" => {
            let o = &f["outcome"];
            let outcome = match kind(o)? {
                "result" => ResponseOutcome::Result(if fields(o)?["value"].is_null() {
                    None
                } else {
                    Some(json_value(&fields(o)?["value"])?)
                }),
                "error" => ResponseOutcome::Error(error_object(&fields(o)?["value"])?),
                _ => {
                    return Err(AdapterError::Domain(
                        "malformed error cannot be encoded".into(),
                    ));
                }
            };
            Ok(WireMessage::Response {
                id: id(&f["id"])?,
                outcome,
            })
        }
        _ => Err(err()),
    }
}
fn field(k: &str, value: Option<Value>) -> Value {
    variant(k, value.map_or_else(|| json!({}), |v| json!({"value":v})))
}
fn encode(args: &Value) -> Result<Value, AdapterError> {
    let d = dialect(&args["d"])?;
    let message = msg(&args["msg"])?;
    let bytes = wire::encode_message(d, &message).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let raw: Value =
        serde_json::from_slice(&bytes).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let object = raw.as_object().ok_or_else(err)?;
    let method = object.get("method").map_or_else(
        || field("absent", None),
        |v| field("valid", Some(v.clone())),
    );
    let params = match object.get("params") {
        None => field("absent", None),
        Some(value) => field("valid", Some(model_params(value)?)),
    };
    let id = match object.get("id") {
        None => field("absent", None),
        Some(value) => {
            let parsed: RequestId = serde_json::from_value(value.clone()).map_err(|_| err())?;
            field("valid", Some(id_model(&parsed)))
        }
    };
    let error = match object.get("error") {
        None => field("absent", None),
        Some(value) => {
            let parsed: AcpError = serde_json::from_value(value.clone()).map_err(|_| err())?;
            field("valid", Some(model_error(&parsed)))
        }
    };
    Ok(variant(
        "object",
        json!({"fields":{"jsonrpc":object.get("jsonrpc"),"method":method,"params":params,"id":id,"error":error,"result":object.get("result").map(model_json)}}),
    ))
}
fn parse(args: &Value) -> Result<Value, AdapterError> {
    let d = dialect(&args["d"])?;
    let raw = &args["x"];
    let bytes = match kind(raw)? {
        "syntaxError" => b"{".to_vec(),
        "array" => b"[]".to_vec(),
        "scalar" => b"1".to_vec(),
        "object" => {
            let f = &fields(raw)?["fields"];
            let method = &f["method"];
            let params = &f["params"];
            let id_field = &f["id"];
            let mut m = Map::new();
            if let Some(v) = f["jsonrpc"].as_str() {
                m.insert("jsonrpc".into(), json!(v));
            }
            if kind(method)? == "valid" {
                m.insert("method".into(), fields(method)?["value"].clone());
            } else if kind(method)? != "absent" {
                m.insert("method".into(), Value::Null);
            }
            if kind(params)? == "valid" {
                m.insert("params".into(), self::params(&fields(params)?["value"])?);
            } else if kind(params)? == "null" {
                m.insert("params".into(), Value::Null);
            } else if kind(params)? == "invalid" {
                m.insert("params".into(), json!(true));
            }
            if kind(id_field)? == "valid" {
                m.insert(
                    "id".into(),
                    serde_json::to_value(id(&fields(id_field)?["value"])?).map_err(|_| err())?,
                );
            } else if kind(id_field)? == "null" {
                m.insert("id".into(), Value::Null);
            } else if kind(id_field)? == "invalid" {
                m.insert("id".into(), json!(true));
            }
            match kind(&f["error"])? {
                "absent" => {}
                "null" => {
                    m.insert("error".into(), Value::Null);
                }
                "invalid" => {
                    m.insert("error".into(), json!({}));
                }
                "valid" => {
                    m.insert(
                        "error".into(),
                        serde_json::to_value(error_object(&fields(&f["error"])?["value"])?)
                            .map_err(|_| err())?,
                    );
                }
                _ => return Err(err()),
            }
            if !f["result"].is_null() {
                m.insert("result".into(), json_value(&f["result"])?);
            }
            serde_json::to_vec(&m).map_err(|_| err())?
        }
        _ => return Err(err()),
    };
    let outcome = wire::parse_message(d, &bytes);
    Ok(match outcome {
        WireMessage::ReplyError { id, error } => variant(
            "replyError",
            json!({"id":id.as_ref().map(id_model),"code":error.code.to_string()}),
        ),
        WireMessage::DropUnaddressedError => variant("dropUnaddressedError", json!({})),
        WireMessage::Request { id, method, params } => variant(
            "ok",
            json!({"message":variant("request",json!({"id":id_model(&id),"method":method,"params":model_params(&params)?}))}),
        ),
        WireMessage::Notification { method, params } => variant(
            "ok",
            json!({"message":variant("notification",json!({"method":method,"params":model_params(&params)?}))}),
        ),
        WireMessage::Response { id, outcome } => {
            let value = match outcome {
                ResponseOutcome::Result(None) => variant("result", json!({"value":null})),
                ResponseOutcome::Error(_error)
                    if kind(&fields(raw)?["fields"]["error"])? == "invalid" =>
                {
                    variant("malformedError", json!({}))
                }
                ResponseOutcome::Result(Some(value)) => {
                    variant("result", json!({"value":model_json(&value)}))
                }
                ResponseOutcome::Error(error) => {
                    variant("error", json!({"value":model_error(&error)}))
                }
            };
            variant(
                "ok",
                json!({"message":variant("response",json!({"id":id_model(&id),"outcome":value}))}),
            )
        }
    })
}
fn bytes(v: &Value) -> Result<Vec<u8>, AdapterError> {
    v.as_array()
        .ok_or_else(err)?
        .iter()
        .map(|x| x.as_str().ok_or_else(err)?.parse::<u8>().map_err(|_| err()))
        .collect()
}
fn encoded_bytes(xs: &[u8]) -> Value {
    json!(xs.iter().map(u8::to_string).collect::<Vec<_>>())
}
fn feed(args: &Value) -> Result<Value, AdapterError> {
    let st = &args["st"];
    let limit = st["maxFrameBytes"]
        .as_str()
        .ok_or_else(err)?
        .parse::<usize>()
        .map_err(|_| err())?;
    let buf = bytes(&st["buf"])?;
    if buf.contains(&10) || buf.len() > limit {
        return Err(AdapterError::Domain("initial frame must be valid".into()));
    }
    let mut line = LineBuffer::new(limit);
    line.feed(&buf).map_err(|_| err())?;
    match line.feed(&bytes(&args["bytes"])?) {
        Err(_) => Ok(json!({"kind":"error","error":null})),
        Ok(frames) => {
            let tail = line
                .flush()
                .map_err(|_| err())?
                .into_iter()
                .next()
                .unwrap_or_default();
            Ok(
                json!({"kind":"ok","value":[frames.iter().map(|x|encoded_bytes(x)).collect::<Vec<_>>(),{"maxFrameBytes":limit.to_string(),"buf":encoded_bytes(&tail)}]}),
            )
        }
    }
}
