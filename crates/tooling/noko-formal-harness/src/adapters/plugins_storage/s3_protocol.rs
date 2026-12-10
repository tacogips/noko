use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_s3_core::{BucketName, ObjectKey, Operation};
use noko_plugin_s3_protocol::{Target, route_request};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "encodeListObjectsXml",
        kind: AdapterKind::Direct { call: encode_list },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "roundtripListObjectsV2",
        kind: AdapterKind::Relational {
            call: roundtrip_list,
            relation: equal,
            why: "encode and parse generated bounded XML",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "encodeError",
        kind: AdapterKind::Direct { call: encode_error },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "resolveTargetRaw",
        kind: AdapterKind::Direct { call: resolve_raw },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "escapeXmlText",
        kind: AdapterKind::Direct { call: escape },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "unescapeNamedXmlText",
        kind: AdapterKind::Relational {
            call: unescape,
            relation: equal,
            why: "named XML entities only",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "percentDecodeUtf8",
        kind: AdapterKind::Relational {
            call: percent_utf8,
            relation: equal,
            why: "invalid UTF-8 input rejected before invoking the string parser",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "percentDecodeRaw",
        kind: AdapterKind::Relational {
            call: percent,
            relation: equal,
            why: "UTF-8 input and output domain",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "routeRequest",
        kind: AdapterKind::Direct { call: route },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Protocol",
        function: "routeRaw",
        kind: AdapterKind::Direct { call: route_raw },
    },
];
fn list_input(v: &Value) -> Result<noko_plugin_s3_protocol::ListObjectsV2, AdapterError> {
    crate::canon::exact_keys(v, &["keys", "prefixes", "token", "truncated"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let strings = |k: &str| {
        v[k].as_array()
            .ok_or_else(|| AdapterError::Decode(k.into()))?
            .iter()
            .map(|x| {
                x.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| AdapterError::Decode(k.into()))
            })
            .collect::<Result<Vec<_>, _>>()
    };
    let token = match &v["token"] {
        Value::Null => None,
        Value::String(s) => Some(s.clone()),
        _ => return Err(AdapterError::Decode("token".into())),
    };
    Ok(noko_plugin_s3_protocol::ListObjectsV2 {
        keys: strings("keys")?,
        common_prefixes: strings("prefixes")?,
        next_continuation_token: token,
        is_truncated: v["truncated"]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode("truncated".into()))?,
    })
}
fn encode_list(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_s3_protocol::encode_list_objects_v2(
        &list_input(v)?
    )))
}
fn roundtrip_list(v: &Value) -> Result<Value, AdapterError> {
    let xml = noko_plugin_s3_protocol::encode_list_objects_v2(&list_input(v)?);
    let list = noko_plugin_s3_protocol::parse_list_objects_v2_xml(xml.as_bytes(), xml.len())
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(
        json!({"keys":list.keys,"prefixes":list.common_prefixes,"token":list.next_continuation_token,"truncated":list.is_truncated}),
    )
}
fn encode_error(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["code", "message"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let code = v["code"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("code".into()))?;
    let message = v["message"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("message".into()))?;
    Ok(json!(noko_plugin_s3_protocol::encode_error(code, message)))
}
fn resolve_raw(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["host", "path", "suffixes"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let host = v["host"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("host".into()))?;
    let path = v["path"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("path".into()))?;
    let suffixes = v["suffixes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("suffixes".into()))?
        .iter()
        .map(|s| {
            s.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("suffix".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(
        match noko_plugin_s3_protocol::resolve_target(host, path, &suffixes) {
            Ok(target) => {
                json!({"bucket":target.bucket.as_ref().map(BucketName::as_str),"key":target.key.as_ref().map(ObjectKey::as_str)})
            }
            Err(_) => Value::Null,
        },
    )
}
fn route_raw(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["host", "path", "suffixes", "method", "listV2"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let string = |k: &str| v[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()));
    let suffixes = v["suffixes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("suffixes".into()))?
        .iter()
        .map(|s| {
            s.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("suffix".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let list = v["listV2"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("listV2".into()))?;
    let method = string("method")?;
    let result =
        noko_plugin_s3_protocol::resolve_target(string("host")?, string("path")?, &suffixes)
            .and_then(|t| route_request(method, &t, list));
    Ok(operation_value(result))
}
fn operation_value(result: Result<Operation, noko_plugin_s3_protocol::ProtocolError>) -> Value {
    match result {
        Ok(op) => {
            let name = match op {
                Operation::ListBuckets => "listBuckets",
                Operation::HeadBucket => "headBucket",
                Operation::ListObjectsV2 => "listObjectsV2",
                Operation::HeadObject => "headObject",
                Operation::GetObject => "getObject",
                Operation::PutObject => "putObject",
                Operation::DeleteObject => "deleteObject",
            };
            json!({"kind":name,"fields":{}})
        }
        Err(_) => Value::Null,
    }
}
fn route(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["method", "hasBucket", "hasKey", "listV2"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let boolean = |key: &str| {
        v[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let bucket = boolean("hasBucket")?.then(|| BucketName::parse("bucket"));
    let key = boolean("hasKey")?.then(|| ObjectKey::parse("key"));
    let target = Target {
        bucket: bucket
            .transpose()
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
        key: key
            .transpose()
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    };
    let method = v["method"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("method".into()))?;
    let result = route_request(method, &target, boolean("listV2")?);
    Ok(match result {
        Ok(op) => {
            let name = match op {
                Operation::ListBuckets => "listBuckets",
                Operation::HeadBucket => "headBucket",
                Operation::ListObjectsV2 => "listObjectsV2",
                Operation::HeadObject => "headObject",
                Operation::GetObject => "getObject",
                Operation::PutObject => "putObject",
                Operation::DeleteObject => "deleteObject",
            };
            json!({"kind":name,"fields":{}})
        }
        Err(_) => Value::Null,
    })
}

fn equal(_: &Value, a: &Value, b: &Value) -> bool {
    a == b
}
fn input(v: &Value) -> Result<&str, AdapterError> {
    crate::canon::exact_keys(v, &["s"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    v["s"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("s".into()))
}
fn escape(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_s3_protocol::escape_xml(input(v)?)))
}
fn unescape(v: &Value) -> Result<Value, AdapterError> {
    let s = input(v)?;
    if s.contains("&#") {
        return Err(AdapterError::Domain("named entities only".into()));
    }
    Ok(json!(
        noko_plugin_s3_protocol::formal_hooks::unescape_xml(s).ok()
    ))
}
fn percent(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["bytes"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let bytes = v["bytes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("bytes".into()))?
        .iter()
        .map(|x| {
            let n = crate::canon::decode_u64(x).map_err(|e| AdapterError::Decode(e.to_string()))?;
            u8::try_from(n).map_err(|_| AdapterError::Decode("byte".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let text =
        std::str::from_utf8(&bytes).map_err(|_| AdapterError::Domain("UTF-8 input".into()))?;
    if text.as_bytes().iter().any(|b| *b >= 128)
        || text.contains("%8")
        || text.contains("%9")
        || text.contains("%A")
        || text.contains("%a")
        || text.contains("%B")
        || text.contains("%b")
        || text.contains("%C")
        || text.contains("%c")
        || text.contains("%D")
        || text.contains("%d")
        || text.contains("%E")
        || text.contains("%e")
        || text.contains("%F")
        || text.contains("%f")
    {
        return Err(AdapterError::Domain("ASCII decoded output".into()));
    }
    Ok(
        match noko_plugin_s3_protocol::formal_hooks::percent_decode(text) {
            Ok(s) => json!(s.bytes().map(|b| b.to_string()).collect::<Vec<_>>()),
            Err(_) => Value::Null,
        },
    )
}

fn percent_utf8(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["bytes"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let bytes = v["bytes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("bytes".into()))?
        .iter()
        .map(|x| {
            let n = crate::canon::decode_u64(x).map_err(|e| AdapterError::Decode(e.to_string()))?;
            u8::try_from(n).map_err(|_| AdapterError::Decode("byte".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(json!(std::str::from_utf8(&bytes).ok().and_then(|s| {
        noko_plugin_s3_protocol::formal_hooks::percent_decode(s).ok()
    })))
}
