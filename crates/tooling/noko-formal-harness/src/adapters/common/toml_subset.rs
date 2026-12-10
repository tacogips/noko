use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_gmail_core::config::{ConfigValue, parse_config};
use serde_json::{Value, json};
use std::collections::BTreeMap;

const MODULE: &str = "Common.TomlSubset";
const HELPER: AdapterKind = AdapterKind::Exempt(Exemption::ModelHelper {
    covered_by: "parse",
});
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "keyChar",
        kind: HELPER,
    },
    AdapterEntry {
        module: MODULE,
        function: "parseValue",
        kind: HELPER,
    },
    AdapterEntry {
        module: MODULE,
        function: "tokenize",
        kind: HELPER,
    },
    AdapterEntry {
        module: MODULE,
        function: "add",
        kind: HELPER,
    },
    AdapterEntry {
        module: MODULE,
        function: "step",
        kind: HELPER,
    },
    AdapterEntry {
        module: MODULE,
        function: "parse",
        kind: AdapterKind::Relational {
            call: parse,
            relation: table_and_error_class,
            why: "The Rust parser returns a sorted map and normalized decimal strings; Lean returns an ordered table and integer values. Both reject invalid syntax by error class. Instagram has no copy of this subset parser: its profile parser uses the toml crate and a different output type.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "validKey",
        kind: HELPER,
    },
    AdapterEntry {
        module: MODULE,
        function: "trim",
        kind: HELPER,
    },
];

fn parse(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["input"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let input = args["input"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("input".into()))?;
    match parse_config(input) {
        Ok(table) => {
            let values: Vec<_> = table
                .into_iter()
                .map(|((section, key), value)| {
                    let value = match value {
                        ConfigValue::Text(value) => json!({"kind":"text","fields":{"value":value}}),
                        ConfigValue::Integer(value) => {
                            json!({"kind":"integer","fields":{"value":value}})
                        }
                        ConfigValue::Boolean(value) => {
                            json!({"kind":"boolean","fields":{"value":value}})
                        }
                    };
                    json!([section, [key, value]])
                })
                .collect();
            Ok(json!({"ok":values}))
        }
        Err(_) => Ok(json!({"error":"invalid configuration"})),
    }
}

fn table_and_error_class(_args: &Value, actual: &Value, expected: &Value) -> bool {
    let error = |v: &Value| {
        v.get("error").is_some() || v.get("kind").and_then(Value::as_str) == Some("error")
    };
    if error(actual) || error(expected) {
        return error(actual) && error(expected);
    }
    let table = |v: &Value| -> Option<BTreeMap<(String, String), Value>> {
        let rows = v.get("ok").or_else(|| v.get("value"))?.as_array()?;
        let mut map = BTreeMap::new();
        for row in rows {
            let pair = row.as_array().filter(|p| p.len() == 2)?;
            let section = pair[0].as_str()?;
            let entry = pair[1].as_array().filter(|p| p.len() == 2)?;
            let key = entry[0].as_str()?;
            if map
                .insert((section.to_owned(), key.to_owned()), entry[1].clone())
                .is_some()
            {
                return None;
            }
        }
        Some(map)
    };
    match (table(actual), table(expected)) {
        (Some(a), Some(b)) => a == b,
        _ => false,
    }
}
