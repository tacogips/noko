use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_s3_core::{EntityTag, ReadConditions};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "conditions",
        kind: AdapterKind::Direct { call: conditions },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "upstreamConditions",
        kind: AdapterKind::Direct {
            call: upstream_conditions,
        },
    },
];

fn tag(v: &Value, key: &str) -> Result<Option<EntityTag>, AdapterError> {
    match &v[key] {
        Value::Null => Ok(None),
        Value::String(s) => EntityTag::parse(s)
            .map(Some)
            .map_err(|_| AdapterError::Domain(format!("invalid {key}"))),
        _ => Err(AdapterError::Decode(key.into())),
    }
}

fn conditions(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["etag", "ifMatch", "ifNoneMatch"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let etag = tag(v, "etag")?;
    let m = tag(v, "ifMatch")?;
    let n = tag(v, "ifNoneMatch")?;
    Ok(json!(
        noko_plugin_s3_backend_posix::formal_hooks::conditions(
            etag.as_ref(),
            m.as_ref(),
            n.as_ref()
        )
        .is_ok()
    ))
}

fn upstream_conditions(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["ifMatch", "ifNoneMatch"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let c = ReadConditions {
        if_match: tag(v, "ifMatch")?,
        if_none_match: tag(v, "ifNoneMatch")?,
    };
    let headers = noko_plugin_s3_backend_upstream::formal_hooks::conditions(&c);
    Ok(json!(
        headers
            .iter()
            .map(|(name, value)| [name.as_str(), value.as_str()])
            .collect::<Vec<_>>()
    ))
}
