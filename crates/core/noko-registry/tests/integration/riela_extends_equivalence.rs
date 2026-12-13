//! Noko's resolved derived workflows equal Riela's for the same inputs.
//!
//! `testdata/riela-compat/extends/expected` holds `riela workflow definition
//! show` runtime documents (Riela 0.3.13) for the committed workflows.
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use serde_json::{Map, Value};
use std::{
    fs,
    path::{Path, PathBuf},
};

fn copy_tree(from: &Path, to: &Path) {
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            // Copying retains the executable bit that scripts require.
            fs::copy(entry.path(), target).unwrap();
        }
    }
}

/// Encoder-only differences of Riela's document, applied to its side.
fn riela_payload(mut payload: Map<String, Value>, noko: &Map<String, Value>) -> Map<String, Value> {
    // Hydration keeps the file name in Riela and removes it in Noko.
    payload.retain(|key, _| !key.ends_with("TemplateFile"));
    // Defaults Riela writes for fields the author omitted.
    for (key, default) in [
        ("agentEnvironment", Value::Object(Map::new())),
        ("variables", Value::Object(Map::new())),
        ("model", Value::String(String::new())),
        ("modelFreeze", Value::Bool(false)),
    ] {
        if !noko.contains_key(key) && payload.get(key) == Some(&default) {
            payload.remove(key);
        }
    }
    if let Some(command) = payload.get_mut("command").and_then(Value::as_object_mut) {
        for (key, default) in [
            ("arguments", Value::Array(Vec::new())),
            ("environment", Value::Object(Map::new())),
        ] {
            let omitted = noko
                .get("command")
                .is_some_and(|authored| authored.get(key).is_none());
            if omitted && command.get(key) == Some(&default) {
                command.remove(key);
            }
        }
    }
    payload
}

/// Noko names a built-in add-on node as a plugin; express Riela's form that way.
fn riela_node(node: &Value) -> Value {
    let mut node = object(node);
    if let Some(addon) = node.remove("addon") {
        let name = addon["name"]
            .as_str()
            .unwrap()
            .replacen("riela/", "noko/", 1);
        node.insert("kind".into(), "plugin".into());
        node.insert("pluginId".into(), name.into());
        for key in ["version", "config"] {
            if let Some(value) = addon.get(key) {
                node.insert(key.into(), value.clone());
            }
        }
    }
    Value::Object(node)
}

/// Loop metadata passes through Noko's typed model, which has its own optional
/// fields; every field both documents carry must agree.
fn shared_fields_agree(noko: &Value, riela: &Value) -> bool {
    match (noko.as_object(), riela.as_object()) {
        (Some(noko), Some(riela)) => noko.iter().all(|(key, value)| {
            riela
                .get(key)
                .is_none_or(|other| shared_fields_agree(value, other))
        }),
        _ => noko == riela,
    }
}

/// Riela re-encodes `scriptPath`, `argvTemplate` and `envTemplate` under other names.
fn noko_payload(mut payload: Map<String, Value>) -> Map<String, Value> {
    if let Some(command) = payload.get_mut("command").and_then(Value::as_object_mut) {
        for (authored, encoded) in [
            ("scriptPath", "executable"),
            ("argvTemplate", "arguments"),
            ("envTemplate", "environment"),
        ] {
            if let Some(value) = command.remove(authored) {
                command.insert(encoded.into(), value);
            }
        }
    }
    payload
}

fn object(value: &Value) -> Map<String, Value> {
    value.as_object().cloned().unwrap_or_default()
}

/// Compare one derived workflow; returns a description of every difference.
fn differences(catalog: &Catalog, name: &str, expected: &Value, workflows: &Path) -> Vec<String> {
    let (_, bundle) = match catalog.load_resolved(&WorkflowQuery {
        name: name.into(),
        scope: WorkflowScope::User,
        origin_id: None,
        include_deactivated: false,
    }) {
        Ok(loaded) => loaded,
        Err(error) => return vec![format!("load: {error}")],
    };
    let root = workflows.to_str().unwrap();
    let text = |value: &Value| value.to_string().replace(root, "$WORKFLOWS");
    let parse = |value: Value| serde_json::from_str::<Value>(&text(&value)).unwrap();
    let mut workflow = parse(serde_json::to_value(&bundle.workflow).unwrap());
    // Riela's model has neither field, so its re-encoded document omits them.
    workflow.as_object_mut().unwrap().remove("metadata");
    if let Some(defaults) = workflow["defaults"].as_object_mut() {
        defaults.remove("supervision");
    }
    let nodes = parse(serde_json::to_value(&bundle.node_payloads).unwrap());
    let riela = &expected["workflow"];
    let mut found = Vec::new();
    let mut check = |label: &str, noko: &Value, riela: &Value| {
        if noko != riela {
            found.push(format!("{label}: noko={noko} riela={riela}"));
        }
    };
    check("workflowId", &workflow["id"], &riela["workflowId"]);
    for (key, riela_key) in [
        ("description", "description"),
        ("defaults", "defaults"),
        ("steps", "steps"),
        ("prompts", "prompts"),
        ("entryStepId", "entryStepId"),
        ("managerStepId", "managerStepId"),
    ] {
        check(key, &workflow[key], &riela[riela_key]);
    }
    // Riela's `nodes` is its runtime projection; the authored registry is this.
    let registry = riela["nodeRegistry"].as_array().unwrap();
    check(
        "nodes",
        &workflow["nodes"],
        &registry.iter().map(riela_node).collect(),
    );
    for key in object(&workflow).keys() {
        let known = [
            "id",
            "description",
            "defaults",
            "steps",
            "prompts",
            "entryStepId",
            "managerStepId",
            "nodes",
            "loop",
        ];
        let empty = workflow[key.as_str()] == serde_json::json!([]);
        if !known.contains(&key.as_str()) && !empty {
            check(key, &workflow[key.as_str()], &riela[key.as_str()]);
        }
    }
    if !shared_fields_agree(&workflow["loop"], &riela["loop"]) {
        check("loop", &workflow["loop"], &riela["loop"]);
    }
    let riela_nodes = object(&expected["nodePayloads"]);
    let nodes = object(&nodes);
    let ids = |map: &Map<String, Value>| Value::from(map.keys().cloned().collect::<Vec<_>>());
    check("node ids", &ids(&nodes), &ids(&riela_nodes));
    for (id, payload) in &nodes {
        let noko = noko_payload(object(payload));
        let riela = riela_payload(object(&riela_nodes[id.as_str()]), &noko);
        for key in noko
            .keys()
            .chain(riela.keys().filter(|k| !noko.contains_key(*k)))
        {
            check(
                &format!("nodePayloads.{id}.{key}"),
                noko.get(key).unwrap_or(&Value::Null),
                riela.get(key).unwrap_or(&Value::Null),
            );
        }
    }
    found
}

fn compare_all(source: &Path, expected: &Path) -> usize {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    copy_tree(source, &home.join("workflows"));
    fs::create_dir(root.join("project")).unwrap();
    let registry = MutableRegistry::new(home.join("temporary-workflows"), root.join("tmp"));
    let catalog = Catalog::new(root.join("project"), home.clone(), registry);
    let mut count = 0;
    let mut failures = Vec::new();
    let mut files: Vec<_> = fs::read_dir(expected)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    files.sort();
    for file in files {
        let name = file.file_stem().unwrap().to_str().unwrap().to_owned();
        let document: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
        let found = differences(&catalog, &name, &document, &home.join("workflows"));
        println!("{name}: {} difference(s)", found.len());
        failures.extend(found.into_iter().map(|d| format!("{name}: {d}")));
        count += 1;
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    count
}

#[test]
fn committed_package_pairs_resolve_as_riela_does() {
    let fixtures =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/riela-compat/extends");
    assert_eq!(
        compare_all(&fixtures.join("workflows"), &fixtures.join("expected")),
        4
    );
}

/// Manual check over a local corpus: `workflows/<id>/` plus `expected/<id>.json`.
#[test]
#[ignore = "requires NOKO_RIELA_EXTENDS_CORPUS produced with the riela binary"]
fn local_corpus_resolves_as_riela_does() {
    let corpus = PathBuf::from(std::env::var_os("NOKO_RIELA_EXTENDS_CORPUS").unwrap());
    let count = compare_all(&corpus.join("workflows"), &corpus.join("expected"));
    println!("compared {count} derived workflows");
}
