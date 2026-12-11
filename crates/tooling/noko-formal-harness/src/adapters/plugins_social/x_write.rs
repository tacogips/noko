//! Differential adapters for X write admission.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Social.XWrite";
macro_rules! entry {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "admitMutation",
        kind: AdapterKind::Relational {
            call: admit_mutation,
            relation: admit_relation,
            why: "The decoded flag selects syntactically complete or truncated fixtures; unsupported fields cannot decode even with complete syntax.",
        },
    },
    entry!("attachmentFixture", attachment_fixture),
    entry!("readBounded", read_bounded),
    entry!("readerOptions", reader_options),
    entry!("validId", valid_id),
    entry!("listSupports", list_supports),
    entry!("articleSupports", article_supports),
    entry!("dmSupports", dm_supports),
    entry!("openapiSupports", openapi_supports),
    entry!("listSelection", list_selection),
    entry!("articleSelection", article_selection),
    entry!("dmSelection", dm_selection),
    entry!("openapiSelection", openapi_selection),
];
fn admit_mutation(v: &Value) -> Result<Value, AdapterError> {
    let supported = v["supported"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("supported".into()))?;
    let complete = v["decoded"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("decoded".into()))?;
    let field = if supported {
        "createList"
    } else {
        "unknownList"
    };
    let actual_supported = noko_plugin_x_write::lists::supports(field);
    let suffix = if complete { "}" } else { "" };
    let document = format!("mutation {{ {field}(name: \"news\") {{ id }} {suffix}");
    let result = noko_plugin_x_write::runtime::decode_mutation(&document, &json!({}));
    let admitted = match result {
        Ok(decoded) if decoded.field == field => true,
        Ok(_) => return Err(AdapterError::Rust("unexpected mutation field".into())),
        Err(error) if error.kind() == std::io::ErrorKind::InvalidInput => false,
        Err(error) => return Err(AdapterError::Rust(error.to_string())),
    };
    Ok(json!({"supported":actual_supported,"admitted":admitted}))
}
fn admit_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    actual.get("supported") == input.get("supported") && actual.get("admitted") == Some(expected)
}

#[cfg(test)]
mod admission_tests {
    use super::{admit_mutation, admit_relation};
    use serde_json::json;

    #[test]
    fn supported_complete_mutation_is_the_only_admitted_fixture() {
        for supported in [false, true] {
            for decoded in [false, true] {
                let input = json!({"supported":supported,"decoded":decoded});
                let actual = admit_mutation(&input).expect("fixture executes");
                assert!(admit_relation(
                    &input,
                    &actual,
                    &json!(supported && decoded)
                ));
            }
        }
    }
}
fn reader_options(v: &Value) -> Result<Value, AdapterError> {
    let has_write = v["containsWriteOption"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("containsWriteOption".into()))?;
    let valid = v["optionsValid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("optionsValid".into()))?;
    let mut flags = Vec::new();
    if has_write {
        flags.push("--write".to_owned());
    }
    if !valid {
        flags.push("--invalid".to_owned());
    }
    Ok(json!(
        noko_plugin_x_cli::formal_hooks::reader_options(&flags, "sdk")
            .ok_or_else(|| AdapterError::Domain("policy".into()))?
    ))
}
fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    v[key]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn number(v: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(&v[key]).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn read_bounded(v: &Value) -> Result<Value, AdapterError> {
    let size = number(v, "size")?;
    if size > 1_000_000 {
        return Err(AdapterError::Domain("size".into()));
    }
    let reader = std::io::repeat(0).take(size);
    Ok(json!(
        noko_plugin_x_write::upload::read_bounded(
            reader,
            number(v, "advertised")?,
            number(v, "limit")?
        )
        .is_ok()
    ))
}
use std::io::Read;
fn valid_id(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_x_write::formal_hooks::valid_id(string(
        v, "value"
    )?)))
}
macro_rules! support {
    ($fn:ident, $module:ident) => {
        fn $fn(v: &Value) -> Result<Value, AdapterError> {
            Ok(json!(noko_plugin_x_write::$module::supports(string(
                v, "field"
            )?)))
        }
    };
}
support!(list_supports, lists);
support!(article_supports, articles);
support!(dm_supports, direct_messages);
support!(openapi_supports, openapi_writes);
macro_rules! selection {
    ($fn:ident, $module:ident) => {
        fn $fn(v: &Value) -> Result<Value, AdapterError> {
            Ok(json!(noko_plugin_x_write::$module::selection_allowed(
                string(v, "field")?,
                string(v, "selection")?
            )))
        }
    };
}
selection!(list_selection, lists);
selection!(article_selection, articles);
selection!(dm_selection, direct_messages);
fn openapi_selection(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_x_write::openapi_writes::selection_allowed(string(v, "selection")?)
    ))
}

fn attachment_fixture(v: &Value) -> Result<Value, AdapterError> {
    let scenario = string(v, "scenario")?;
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Domain(e.to_string()))?;
    let root = temp
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let file = root.join("image.jpg");
    let handle = std::fs::File::create(&file).map_err(|e| AdapterError::Domain(e.to_string()))?;
    handle
        .set_len(if scenario == "oversize" { 5_000_001 } else { 1 })
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let path = match scenario {
        "regular" | "oversize" => file,
        "relative" => std::path::PathBuf::from("image.jpg"),
        "device" => std::path::PathBuf::from("/dev/zero"),
        "symlink" => {
            let link = root.join("link.jpg");
            #[cfg(unix)]
            std::os::unix::fs::symlink(&file, &link)
                .map_err(|e| AdapterError::Domain(e.to_string()))?;
            link
        }
        "fifo" => {
            let fifo = root.join("pipe.jpg");
            #[cfg(unix)]
            {
                let status = std::process::Command::new("/usr/bin/mkfifo")
                    .env_clear()
                    .arg(&fifo)
                    .status()
                    .map_err(|e| AdapterError::Domain(e.to_string()))?;
                if !status.success() {
                    return Err(AdapterError::Domain("mkfifo failed".into()));
                }
            }
            #[cfg(not(unix))]
            return Err(AdapterError::Domain("FIFO fixture requires Unix".into()));
            #[cfg(unix)]
            fifo
        }
        _ => return Err(AdapterError::Domain("scenario".into())),
    };
    let roots = json!([root.to_string_lossy()]).to_string();
    let input = noko_plugin_x_write::media::AttachmentInput {
        kind: "image".into(),
        file_path: path.to_string_lossy().into_owned(),
        alt_text: None,
    };
    Ok(json!(
        noko_plugin_x_write::media::preflight_attachments(&[input], Some(&roots)).is_ok()
    ))
}
