use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "workflowExitCode",
        kind: AdapterKind::Direct {
            call: workflow_exit_code,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "operatorPolicyFixture",
        kind: AdapterKind::Direct {
            call: operator_policy_fixture,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "pluginModeBlocked",
        kind: AdapterKind::Direct {
            call: plugin_mode_blocked,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "admitRequest",
        kind: AdapterKind::Direct {
            call: admit_request,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "workflowEnvelope",
        kind: AdapterKind::Direct {
            call: workflow_envelope,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "detectFormat",
        kind: AdapterKind::Direct {
            call: detect_format,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.Anydoc",
        function: "validVersion",
        kind: AdapterKind::Direct {
            call: valid_version,
        },
    },
];

fn workflow_exit_code(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["case"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let scenario = v["case"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("case".into()))?;
    let tmp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::write(tmp.path().join("document.csv"), "name,value\na,1\n")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let input = match scenario {
        "success" => json!({"version":"1", "addon":{"inputs":{"paths":["document.csv"]}}}).to_string(),
        "policy" => json!({"version":"1", "addon":{"config":{"binaryPath":"x"},"inputs":{"paths":["document.csv"]}}}).to_string(),
        "invalid" => "{".to_owned(),
        _ => return Err(AdapterError::Domain("workflow scenario".into())),
    };
    let root = tmp
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let context = noko_plugin_anydoc_cli::Context {
        working_directory: root.clone(),
        temporary_directory: root,
        operator_bin: None,
        plugin_mode: true,
        input,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let outcome = runtime.block_on(noko_plugin_anydoc_cli::run(
        &["workflow-convert".into()],
        &context,
    ));
    Ok(json!(outcome.code.to_string()))
}

fn valid_version(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["s"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let s = input
        .get("s")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("s".into()))?;
    Ok(json!(
        noko_plugin_anydoc_external::formal_hooks::valid_version(s)
    ))
}

fn bool_field(v: &Value, key: &str) -> Result<bool, AdapterError> {
    v.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}

fn admit_request(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(
        v,
        &[
            "cliOverride",
            "scopes",
            "envBlocked",
            "badVersion",
            "paths",
            "maxDocuments",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let paths = v["paths"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("paths".into()))?;
    if !paths.iter().all(Value::is_string) {
        return Err(AdapterError::Decode("paths".into()));
    }
    let cap = crate::canon::decode_u64(&v["maxDocuments"])
        .map_err(|_| AdapterError::Decode("maxDocuments".into()))?;
    let scopes = v["scopes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("scopes".into()))?;
    if scopes.len() != 6 {
        return Err(AdapterError::Domain("six scope lists required".into()));
    }
    let mut request = json!({"version": if bool_field(v,"badVersion")? { "2" } else { "1" },
        "config": {}, "inputs": {}, "variables": {},
        "addon": {"env": if bool_field(v,"envBlocked")? { json!({"X":"x"}) } else { json!({}) },
        "config": {"maxDocuments":cap}, "inputs": {"paths":paths}, "variables": {}}});
    for (i, scope) in scopes.iter().enumerate() {
        let keys = scope
            .as_array()
            .ok_or_else(|| AdapterError::Decode("scope".into()))?;
        let field = ["config", "inputs", "variables"][i % 3];
        let target = if i < 3 {
            &mut request[field]
        } else {
            &mut request["addon"][field]
        };
        let object = target
            .as_object_mut()
            .ok_or_else(|| AdapterError::Decode("scope".into()))?;
        for key in keys {
            let key = key
                .as_str()
                .ok_or_else(|| AdapterError::Decode("scope key".into()))?;
            object.insert(key.to_owned(), json!("x"));
        }
    }
    match noko_plugin_anydoc_cli::parse_workflow_request(&request, bool_field(v, "cliOverride")?) {
        Ok(r) => Ok(json!({"ok":r.paths})),
        Err(noko_plugin_anydoc_core::ErrorKind::PolicyBlocked) => {
            Ok(json!({"error":"policyBlocked"}))
        }
        Err(noko_plugin_anydoc_core::ErrorKind::InvalidArgument) => {
            Ok(json!({"error":"invalidPath"}))
        }
        Err(noko_plugin_anydoc_core::ErrorKind::ResourceLimit) => {
            Ok(json!({"error":"tooManyDocuments"}))
        }
        Err(e) => Err(AdapterError::Rust(format!(
            "unexpected admission error: {e:?}"
        ))),
    }
}

fn detect_format(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["content"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let bytes = v["content"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("content".into()))?
        .iter()
        .map(|b| {
            let n = crate::canon::decode_u64(b).map_err(|_| AdapterError::Decode("byte".into()))?;
            u8::try_from(n).map_err(|_| AdapterError::Decode("byte".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(json!(
        match noko_plugin_anydoc_core::detect_format(&bytes) {
            Some(noko_plugin_anydoc_core::Format::Pdf) => Some("pdf"),
            Some(noko_plugin_anydoc_core::Format::Rtf) => Some("rtf"),
            _ => None,
        }
    ))
}

fn workflow_envelope(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["documents"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let docs = v["documents"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("documents".into()))?
        .iter()
        .map(|d| {
            crate::canon::exact_keys(d, &["ok", "markdown"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            let ok = bool_field(d, "ok")?;
            let markdown = d["markdown"]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("markdown".into()))?;
            Ok(json!({"status":if ok { "ok" } else { "failed" },"markdown":markdown}))
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let out = noko_plugin_anydoc_cli::workflow_envelope(json!("addon"), json!("step"), docs, false);
    Ok(
        json!({"status":out["status"],"exitCode":"0","documentCount":out["documentCount"].as_u64().unwrap_or_default().to_string(),"convertedCount":out["convertedCount"].as_u64().unwrap_or_default().to_string(),"failedCount":out["failedCount"].as_u64().unwrap_or_default().to_string(),"markdown":out["markdown"],"replyText":out["replyText"],"hasMarkdown":out["when"]["has_markdown"],"hasFailures":out["when"]["has_failures"]}),
    )
}

fn operator_policy_fixture(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["case"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if v["case"] != "fixed" {
        return Err(AdapterError::Domain("operator policy fixture".into()));
    }
    Ok(json!(noko_plugin_anydoc_external::is_operator_path(
        std::path::Path::new("/unlisted/tool"),
        &[]
    )))
}

fn plugin_mode_blocked(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["pluginMode", "workflow"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let plugin_mode = bool_field(v, "pluginMode")?;
    let workflow = bool_field(v, "workflow")?;
    let context = noko_plugin_anydoc_cli::Context {
        working_directory: std::env::temp_dir(),
        temporary_directory: std::env::temp_dir(),
        operator_bin: None,
        plugin_mode,
        input: "{}".into(),
    };
    let command = if workflow {
        "workflow-convert"
    } else {
        "detect"
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = runtime.block_on(noko_plugin_anydoc_cli::run(&[command.into()], &context));
    let output: Value =
        serde_json::from_str(&result.output).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(output["error"]["kind"] == "policyBlocked"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn plugin_mode_gate_replays_runtime() {
        for plugin in [false, true] {
            for workflow in [false, true] {
                let result =
                    plugin_mode_blocked(&json!({"pluginMode": plugin, "workflow": workflow}));
                assert_eq!(result.ok(), Some(json!(plugin && !workflow)));
            }
        }
    }
}
