//! CLI request bounds observed through the public API.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_pdf_core::Limits;
use serde_json::Value;

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "parseWorkflowRequest",
        kind: AdapterKind::Direct {
            call: parse_workflow_request,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "rootLeafAccepted",
        kind: AdapterKind::Relational {
            call: root_leaf_accepted,
            relation: |_, a, b| a == b,
            why: "A temporary filesystem supplies actual directories and symlinked parents to root_leaf.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "capFindings",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validateStructure",
        }),
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "validateStructure",
        kind: AdapterKind::Relational {
            call: validate_structure,
            relation: |_, a, b| a == b,
            why: "Build a PDF page graph and project the actual validation report.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "writeManyOutcome",
        kind: AdapterKind::Relational {
            call: write_many_outcome,
            relation: |_, a, b| a == b,
            why: "Public dispatch publishes an extracted attachment in a temporary directory, with and without a pre-existing output.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "workerEncode",
        kind: AdapterKind::Direct {
            call: worker_encode,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "workerDecode",
        kind: AdapterKind::Direct {
            call: worker_decode,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "workerErrorKind",
        kind: AdapterKind::Direct {
            call: worker_error_kind,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "forbiddenOverrideKey",
        kind: AdapterKind::Direct {
            call: forbidden_override_key,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "redactAddonKeys",
        kind: AdapterKind::Direct {
            call: redact_addon_keys,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "redactPasswords",
        kind: AdapterKind::KnownDivergence {
            call: redact_passwords,
            relation: password_content_relation,
            finding: "P9-DIV-PDF-PASSWORD-CONTENT: Rust also removes retained fields and values containing passwords",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "workerRequestCap",
        kind: AdapterKind::Direct {
            call: worker_request_cap,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.ReadCli",
        function: "workflowRequestCap",
        kind: AdapterKind::Direct {
            call: workflow_request_cap,
        },
    },
];
fn parse_workflow_request(input: &Value) -> Result<Value, AdapterError> {
    let mut request = serde_json::Map::new();
    let mut addon = serde_json::Map::new();
    for key in ["version", "env", "config", "inputs", "variables"] {
        let value = input
            .get(key)
            .ok_or_else(|| AdapterError::Decode(format!("missing {key}")))?;
        let present = match key {
            "version" => input.get("versionPresent").and_then(Value::as_bool),
            "env" => input.get("envPresent").and_then(Value::as_bool),
            _ => Some(!value.is_null()),
        }
        .ok_or_else(|| AdapterError::Decode(format!("missing presence flag for {key}")))?;
        if present {
            if key == "version" {
                request.insert(key.into(), value.clone());
            } else {
                addon.insert(key.into(), value.clone());
            }
        }
    }
    for (field, key) in [
        ("topConfig", "config"),
        ("topInputs", "inputs"),
        ("topVariables", "variables"),
    ] {
        let value = input
            .get(field)
            .ok_or_else(|| AdapterError::Decode(format!("missing {field}")))?;
        if !value.is_null() {
            request.insert(key.into(), value.clone());
        }
    }
    request.insert("addon".into(), Value::Object(addon));
    let role = match input.get("role").and_then(Value::as_str) {
        Some("full") => noko_plugin_pdf_cli::Role::Full,
        Some("reader") => noko_plugin_pdf_cli::Role::Reader,
        _ => return Err(AdapterError::Decode("invalid role".into())),
    };
    Ok(Value::Bool(
        noko_plugin_pdf_cli::workflow::parse_workflow_request(&Value::Object(request), role)
            .is_ok(),
    ))
}

fn write_many_outcome(input: &Value) -> Result<Value, AdapterError> {
    let succeeds = input
        .get("publicationSucceeded")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("missing publicationSucceeded".into()))?;
    let expected_before = if succeeds {
        serde_json::json!([])
    } else {
        serde_json::json!(["out.bin"])
    };
    if input.get("before") != Some(&expected_before)
        || input.get("published") != Some(&serde_json::json!(["out.bin"]))
        || input.get("remaining") != Some(&expected_before)
        || input.get("rollbackSucceeded") != Some(&Value::Bool(true))
    {
        return Err(AdapterError::Domain(
            "unsupported publication fixture".into(),
        ));
    }
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::create_dir(temp.path().join("output"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::write(
        temp.path().join("input.pdf"),
        noko_plugin_pdf_core::synth::with_attachment("out.bin", b"new"),
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let destination = temp.path().join("output/out.bin");
    if !succeeds {
        std::fs::write(&destination, b"old").map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let ctx = noko_plugin_pdf_cli::Context {
        working_directory: temp.path().to_owned(),
        plugin_mode: true,
        stdin: Vec::new(),
        worker_executable: None,
        supervisor: noko_plugin_pdf_cli::SupervisorMode::InProcess,
    };
    let args = ["extract-attachments", "input.pdf", "--output-dir", "output"].map(str::to_owned);
    let response =
        noko_plugin_pdf_cli::dispatch(noko_plugin_pdf_cli::Role::Full, &args, &ctx, None);
    let envelope: Value =
        serde_json::from_str(&response.output).map_err(|e| AdapterError::Rust(e.to_string()))?;
    if succeeds && response.exit_code != 0
        || !succeeds
            && envelope.pointer("/error/kind").and_then(Value::as_str) != Some("outputExists")
    {
        return Err(AdapterError::Rust(format!(
            "unexpected dispatch result: {}",
            response.output
        )));
    }
    let contents = std::fs::read(&destination).map_err(|e| AdapterError::Rust(e.to_string()))?;
    if contents != if succeeds { b"new" } else { b"old" } {
        return Err(AdapterError::Rust("unexpected published content".into()));
    }
    let mut names = std::fs::read_dir(temp.path().join("output"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .map(|entry| {
            entry
                .map(|entry| entry.file_name().to_string_lossy().into_owned())
                .map_err(|e| AdapterError::Rust(e.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    names.sort();
    Ok(serde_json::json!(names))
}

fn validate_structure(input: &Value) -> Result<Value, AdapterError> {
    use super::pdf_graph_build::{Graph, build};
    let depth = number(input, "depth")?;
    let repeats = number(input, "repeats")?;
    let cycle = input
        .get("cycle")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("missing cycle".into()))?;
    if !matches!(depth, 0 | 130)
        || repeats > 300
        || (depth == 130 && (repeats != 0 || cycle))
        || (cycle && repeats != 0)
    {
        return Err(AdapterError::Domain("graph fixture limit exceeded".into()));
    }
    let last = depth + 2;
    let mut nodes = vec![(1, "catalog".to_owned())];
    let mut edges = vec![(1, "kids".to_owned(), 2)];
    for id in 2..=last {
        nodes.push((id, "pagesNode".to_owned()));
        if id < last {
            edges.push((id, "kids".to_owned(), id + 1));
        }
    }
    if cycle {
        edges.push((last, "kids".to_owned(), 2));
    } else {
        nodes.push((last + 1, "page".to_owned()));
        edges.extend((0..=repeats).map(|_| (last, "kids".to_owned(), last + 1)));
    }
    let mut doc = build(&Graph {
        nodes,
        edges,
        root: 1,
    })?;
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let report = noko_plugin_pdf_read::validate_structure(&bytes, &Limits::default());
    Ok(
        serde_json::json!({"findingCount": report.findings.len(), "hasCycle": report.findings.iter().any(|f| f.code == "pageTreeCycle"), "hasLimit": report.findings.iter().any(|f| f.code == "limitExceeded")}),
    )
}

fn root_leaf_accepted(input: &Value) -> Result<Value, AdapterError> {
    let components: Vec<String> = serde_json::from_value(
        input
            .get("components")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("missing components".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let symlinks: Vec<String> = serde_json::from_value(
        input
            .get("symlinks")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("missing symlinks".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let absolute = input
        .get("absolute")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("missing absolute".into()))?;
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut parent = temp.path().to_path_buf();
    for component in components.iter().take(components.len().saturating_sub(1)) {
        if component.is_empty()
            || component == "."
            || component == ".."
            || component.contains(['/', '\0'])
        {
            break;
        }
        parent.push(component);
        if symlinks.contains(component) {
            #[cfg(unix)]
            std::os::unix::fs::symlink(temp.path(), &parent)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            #[cfg(not(unix))]
            return Err(AdapterError::Domain("symlink fixture requires Unix".into()));
            break;
        }
        std::fs::create_dir_all(&parent).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let mut path = components.join("/");
    if absolute {
        path.insert(0, '/');
    }
    let ctx = noko_plugin_pdf_cli::Context {
        working_directory: temp.path().to_owned(),
        plugin_mode: true,
        stdin: Vec::new(),
        worker_executable: None,
        supervisor: noko_plugin_pdf_cli::SupervisorMode::InProcess,
    };
    Ok(Value::Bool(
        noko_plugin_pdf_cli::formal_hooks::root_leaf(&ctx, &path).is_ok(),
    ))
}

fn worker_encode(input: &Value) -> Result<Value, AdapterError> {
    let bytes: Vec<u8> = serde_json::from_value(
        input
            .get("bytes")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("missing bytes".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(Value::String(noko_plugin_pdf_cli::formal_hooks::encode(
        &bytes,
    )))
}

fn worker_decode(input: &Value) -> Result<Value, AdapterError> {
    let encoded = input
        .get("encoded")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing encoded".into()))?;
    Ok(serde_json::json!(
        noko_plugin_pdf_cli::formal_hooks::decode(encoded).ok()
    ))
}

fn worker_error_kind(input: &Value) -> Result<Value, AdapterError> {
    let kind = input
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing kind".into()))?;
    Ok(serde_json::json!(
        noko_plugin_pdf_cli::formal_hooks::error_kind(kind).map(noko_plugin_pdf_core::kind_name)
    ))
}

fn forbidden_override_key(input: &Value) -> Result<Value, AdapterError> {
    let key = input
        .get("key")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing key".into()))?;
    let mut nested = serde_json::Map::new();
    nested.insert(key.to_owned(), Value::Bool(true));
    let request =
        serde_json::json!({"addon": {"inputs": {"operation":"validate", "probe": nested}}});
    Ok(Value::Bool(
        noko_plugin_pdf_cli::workflow::parse_workflow_request(
            &request,
            noko_plugin_pdf_cli::Role::Full,
        )
        .is_err(),
    ))
}

fn redact_addon_keys(input: &Value) -> Result<Value, AdapterError> {
    let keys: Vec<String> = serde_json::from_value(
        input
            .get("keys")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("missing keys".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let mut object = serde_json::Map::new();
    for key in &keys {
        object.insert(key.clone(), Value::Bool(true));
    }
    let mut value = Value::Object(object);
    noko_plugin_pdf_cli::formal_hooks::redact_passwords(&mut value)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let retained = keys
        .into_iter()
        .filter(|key| value.get(key).is_some())
        .collect::<Vec<_>>();
    Ok(serde_json::json!(retained))
}

fn redact_passwords(input: &Value) -> Result<Value, AdapterError> {
    let mut value = input
        .get("value")
        .cloned()
        .ok_or_else(|| AdapterError::Decode("missing value".into()))?;
    match noko_plugin_pdf_cli::formal_hooks::redact_passwords(&mut value) {
        Ok(()) => Ok(serde_json::json!({"ok": value})),
        Err(_) => Ok(serde_json::json!({"error": "redactionFailure"})),
    }
}

fn password_content_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    fn collect(value: &Value, secrets: &mut Vec<String>) {
        match value {
            Value::Object(map) => {
                for (key, value) in map {
                    let key: String = key
                        .chars()
                        .filter(|c| *c != '_' && *c != '-')
                        .flat_map(char::to_lowercase)
                        .collect();
                    if key.contains("password")
                        && let Some(secret) = value.as_str().filter(|s| !s.is_empty())
                    {
                        secrets.push(secret.to_owned());
                    }
                    collect(value, secrets);
                }
            }
            Value::Array(values) => {
                for value in values {
                    collect(value, secrets);
                }
            }
            _ => {}
        }
    }
    fn agrees(actual: &Value, expected: &Value, secrets: &[String]) -> bool {
        // Scrubbing also replaces secret substrings in object keys and values.
        // Adjacent or overlapping matches collapse into one marker, as in the shared scrubber.
        let scrub = |s: &str| {
            let bytes = s.as_bytes();
            let mut marked = vec![false; bytes.len()];
            for secret in secrets {
                let pattern = secret.as_bytes();
                for start in 0..bytes.len() {
                    if bytes[start..].starts_with(pattern) {
                        marked[start..start + pattern.len()].fill(true);
                    }
                }
            }
            let mut out = Vec::new();
            let mut in_run = false;
            for (byte, mark) in bytes.iter().zip(&marked) {
                if *mark {
                    if !in_run {
                        out.extend_from_slice(b"[REDACTED]");
                    }
                } else {
                    out.push(*byte);
                }
                in_run = *mark;
            }
            String::from_utf8_lossy(&out).into_owned()
        };
        match (actual, expected) {
            (Value::Object(actual), Value::Object(expected)) => {
                actual.len() == expected.len()
                    && expected.iter().all(|(key, value)| {
                        actual
                            .get(&scrub(key))
                            .is_some_and(|a| agrees(a, value, secrets))
                    })
            }
            (Value::Array(actual), Value::Array(expected)) => {
                actual.len() == expected.len()
                    && actual
                        .iter()
                        .zip(expected)
                        .all(|(a, e)| agrees(a, e, secrets))
            }
            (Value::String(actual), Value::String(expected)) => actual == &scrub(expected),
            _ => actual == expected,
        }
    }

    let mut secrets = Vec::new();
    collect(&input["value"], &mut secrets);
    if actual == &serde_json::json!({"error": "redactionFailure"}) {
        // A secret in serialized JSON can make a safe replacement invalid JSON;
        // Rust suppresses that response rather than returning the Lean value.
        let serialized = expected.to_string();
        return secrets.iter().any(|secret| serialized.contains(secret));
    }
    actual
        .get("ok")
        .is_some_and(|value| agrees(value, expected, &secrets))
}

fn number(input: &Value, field: &str) -> Result<u64, AdapterError> {
    let value = input
        .get(field)
        .ok_or_else(|| AdapterError::Decode(format!("missing {field}")))?;
    crate::canon::decode_u64(value).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn worker_request_cap(input: &Value) -> Result<Value, AdapterError> {
    let limits = Limits {
        max_input_bytes: number(input, "maxInputBytes")?,
        max_merge_inputs: number(input, "maxMergeInputs")?,
        ..Limits::default()
    };
    Ok(Value::String(
        noko_plugin_pdf_cli::worker_request_cap(&limits).to_string(),
    ))
}
fn workflow_request_cap(input: &Value) -> Result<Value, AdapterError> {
    Ok(Value::String(
        noko_plugin_pdf_cli::workflow_request_cap(number(input, "maxInputBytes")?).to_string(),
    ))
}

#[cfg(test)]
mod tests {
    use noko_plugin_pdf_cli::{Context, Role, SupervisorMode, formal_hooks, workflow};
    use serde_json::json;

    #[test]
    fn password_relation_handles_single_character_in_nested_keys() {
        let input =
            json!({"value":{"child":[{"userPassword":"secret"},{"keep":1}],"password":"l"}});
        let expected = json!({"child":[{}, {"keep":1}]});
        let actual = super::redact_passwords(&input).unwrap();
        assert!(super::password_content_relation(&input, &actual, &expected));
        let numeric_input =
            json!({"value":{"child":[{"userPassword":"secret"},{"keep":1}],"password":"1"}});
        let numeric_actual = super::redact_passwords(&numeric_input).unwrap();
        assert_eq!(numeric_actual, json!({"error":"redactionFailure"}));
        assert!(super::password_content_relation(
            &numeric_input,
            &numeric_actual,
            &expected
        ));
        assert!(!super::password_content_relation(
            &input,
            &json!({}),
            &expected
        ));
    }

    #[test]
    fn worker_codec_and_redaction_hooks_exercise_real_implementations() {
        for bytes in [&[][..], &[0], &[255, 0], &[0, 127, 255], &[1, 2, 3, 4]] {
            let encoded = formal_hooks::encode(bytes);
            assert_eq!(formal_hooks::decode(&encoded).unwrap(), bytes);
        }
        for encoded in ["A", "AB==", "AA=A", "AAA=AAAA", "!!!!"] {
            assert!(formal_hooks::decode(encoded).is_err(), "{encoded}");
        }
        assert!(formal_hooks::decode(&"A".repeat(1024 * 1024 + 1)).is_err());
        let mut value = json!({"password":"secret", "nested":[{"ownerPassword":"secret", "keep":1}, {"userPassword":"secret"}], "Password":"secret"});
        formal_hooks::redact_passwords(&mut value).unwrap();
        assert_eq!(value, json!({"nested":[{"keep":1}, {}]}));
        assert!(formal_hooks::error_kind("workerFailed").is_some());
        assert!(formal_hooks::error_kind("notAnError").is_none());
    }

    #[test]
    fn workflow_parser_and_plugin_root_reject_hostile_inputs() {
        let denied = json!({"addon":{"inputs":{"operation":"rotate", "inPlace":true}}});
        assert!(workflow::parse_workflow_request(&denied, Role::Full).is_err());
        let forbidden = json!({"addon":{"inputs":{"operation":"validate", "workerPath":"bad"}}});
        assert!(workflow::parse_workflow_request(&forbidden, Role::Full).is_err());
        let temp = tempfile::tempdir().unwrap();
        let ctx = Context {
            working_directory: temp.path().to_owned(),
            plugin_mode: true,
            stdin: Vec::new(),
            worker_executable: None,
            supervisor: SupervisorMode::InProcess,
        };
        for path in ["../escape", "/absolute", "bad\0name"] {
            assert!(formal_hooks::root_leaf(&ctx, path).is_err(), "{path:?}");
        }
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink("/", temp.path().join("link")).unwrap();
            assert!(formal_hooks::root_leaf(&ctx, "link/escape").is_err());
        }
        assert!(formal_hooks::root_leaf(&ctx, "safe.pdf").is_ok());
    }

    #[test]
    fn validation_handles_deep_and_cyclic_built_page_graphs() {
        use super::super::pdf_graph_build::{Graph, build};
        use noko_plugin_pdf_core::Limits;
        for depth in [8, 130] {
            let mut nodes = vec![(1, "catalog".to_owned())];
            let mut edges = vec![(1, "kids".to_owned(), 2)];
            for id in 2..=depth {
                nodes.push((id, "pagesNode".to_owned()));
                if id < depth {
                    edges.push((id, "kids".to_owned(), id + 1));
                }
            }
            edges.push((depth, "kids".to_owned(), 2));
            let graph = Graph {
                nodes,
                edges,
                root: 1,
            };
            let mut doc = build(&graph).unwrap();
            let mut bytes = Vec::new();
            doc.save_to(&mut bytes).unwrap();
            let report = noko_plugin_pdf_read::validate_structure(&bytes, &Limits::default());
            assert!(report.findings.len() <= 256);
            assert!(
                report.findings.iter().any(|finding| finding.code
                    == if depth == 8 {
                        "pageTreeCycle"
                    } else {
                        "limitExceeded"
                    }),
                "{report:?}"
            );
        }
    }

    #[test]
    fn graph_validation_caps_many_cycle_findings() {
        use super::super::pdf_graph_build::{Graph, build};
        let mut edges = vec![(1, "kids".to_owned(), 2)];
        edges.extend((0..300).map(|_| (2, "kids".to_owned(), 3)));
        let graph = Graph {
            nodes: vec![
                (1, "catalog".to_owned()),
                (2, "pagesNode".to_owned()),
                (3, "page".to_owned()),
            ],
            edges,
            root: 1,
        };
        let mut doc = build(&graph).unwrap();
        let mut bytes = Vec::new();
        doc.save_to(&mut bytes).unwrap();
        let report = noko_plugin_pdf_read::validate_structure(
            &bytes,
            &noko_plugin_pdf_core::Limits::default(),
        );
        assert_eq!(report.findings.len(), 256);
        assert!(
            report
                .findings
                .iter()
                .any(|finding| finding.code == "pageTreeCycle")
        );
    }

    #[test]
    fn write_many_dispatch_preflight_and_success() {
        for succeeds in [false, true] {
            let before = if succeeds {
                json!([])
            } else {
                json!(["out.bin"])
            };
            let input = json!({"before":before,"published":["out.bin"],"remaining":before,"publicationSucceeded":succeeds,"rollbackSucceeded":true});
            assert_eq!(
                super::write_many_outcome(&input).unwrap(),
                json!(["out.bin"])
            );
        }
    }

    #[test]
    fn root_leaf_boundary_fixtures_match_model() {
        for (path, expected) in [
            (
                json!({"absolute":false,"components":["safe","nested","out.pdf"],"symlinks":[]}),
                true,
            ),
            (
                json!({"absolute":false,"components":["..","out.pdf"],"symlinks":[]}),
                false,
            ),
            (
                json!({"absolute":true,"components":["out.pdf"],"symlinks":[]}),
                false,
            ),
            (
                json!({"absolute":false,"components":["link","out.pdf"],"symlinks":["link"]}),
                false,
            ),
            (
                json!({"absolute":false,"components":["bad\u{0}name"],"symlinks":[]}),
                false,
            ),
        ] {
            assert_eq!(super::root_leaf_accepted(&path).unwrap(), json!(expected));
        }
    }

    #[test]
    fn attachment_names_are_sanitized_by_the_read_api() {
        use noko_plugin_pdf_core::{Limits, load::load_document, synth};
        let limits = Limits::default();
        for (input, expected) in [("../../passwd", "passwd"), ("folder/name.txt", "name.txt")] {
            let bytes = synth::with_attachment(input, b"fixture");
            let document = load_document(&bytes, &limits, None, false).unwrap();
            let attachments = noko_plugin_pdf_read::list_attachments(&document, &limits).unwrap();
            assert_eq!(attachments[0].sanitized_name, expected);
        }
    }
}
