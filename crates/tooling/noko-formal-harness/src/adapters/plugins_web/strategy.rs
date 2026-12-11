use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Web.Strategy",
        function: "validateFeedXml",
        kind: AdapterKind::Direct {
            call: validate_feed_xml,
        },
    },
    AdapterEntry {
        module: "Plugins.Web.Strategy",
        function: "extractJsonPayload",
        kind: AdapterKind::Direct {
            call: extract_json_payload,
        },
    },
];

fn extract_json_payload(value: &Value) -> Result<Value, AdapterError> {
    let input = value["input"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("input".into()))?;
    Ok(noko_plugin_web_llm::extract_json_payload(input).unwrap_or(Value::Null))
}

fn validate_feed_xml(value: &Value) -> Result<Value, AdapterError> {
    let xml = value["xml"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("xml".into()))?;
    Ok(json!(
        noko_plugin_web_strategy::validate_feed_xml(xml).is_ok()
    ))
}
