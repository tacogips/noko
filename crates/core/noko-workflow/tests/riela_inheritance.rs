//! Object-form `extends`: declaration parsing and each transformation.
use noko_workflow::{
    inherit::riela::{Declaration, DerivedError, authored_identity, is_derived},
    instance::PatchError,
    model::{AuthoredWorkflow, NodeId},
    validate::NodePayloads,
};
use serde_json::{Value, json};

fn declaration(extends: Value) -> Declaration {
    Declaration::from_value(&json!({"workflowId":"derived", "extends":extends}))
        .unwrap()
        .unwrap()
}

fn base(ids: &[&str]) -> AuthoredWorkflow {
    serde_json::from_value(json!({
        "workflowId":"base",
        "description":"codex base",
        "nodes": ids.iter().map(|id| json!({"id":id, "nodeFile":format!("nodes/codex-{id}.json")}))
            .collect::<Vec<_>>(),
        "steps": ids.iter().map(|id| json!({"id":id, "nodeId":id})).collect::<Vec<_>>(),
    }))
    .unwrap()
}

fn payloads(entries: &[(&str, Value)]) -> NodePayloads {
    entries
        .iter()
        .map(|(id, payload)| (NodeId::new(*id).unwrap(), payload.clone()))
        .collect()
}

fn agent() -> Value {
    json!({"executionBackend":"codex-agent", "model":"gpt", "agentSandbox":"workspace-write"})
}

fn payload<'a>(nodes: &'a NodePayloads, id: &str) -> &'a Value {
    &nodes[&NodeId::new(id).unwrap()]
}

#[test]
fn replacements_are_longest_first_then_byte_order_and_sequential() {
    let declaration = declaration(json!({"workflowId":"base", "stringReplacements":
        {"codex":"x", "codex-agent":"claude-code-agent", "ab":"1", "aa":"b"}}));
    let (_, nodes) = declaration
        .apply(
            &base(&["n"]),
            &payloads(&[(
                "n",
                json!({"executionBackend":"codex-agent", "note":"codex aab",
                    "list":["codex"], "codex":"key is kept"}),
            )]),
        )
        .unwrap();
    let node = payload(&nodes, "n");
    assert_eq!(node["executionBackend"], "claude-code-agent");
    // "aa" precedes "ab", and its output is then rewritten by later entries.
    assert_eq!(node["note"], "x bb");
    assert_eq!(node["list"][0], "x");
    assert_eq!(node["codex"], "key is kept");
}

#[test]
fn replacements_preserve_resource_paths_and_rewrite_identifiers() {
    let declaration = declaration(json!({"workflowId":"base",
        "stringReplacements":{"codex":"claude"}}));
    let (workflow, nodes) = declaration
        .apply(
            &base(&["codex-step"]),
            &payloads(&[(
                "codex-step",
                json!({"id":"codex-step", "promptTemplateFile":"prompts/codex.md",
                    "command":{"executable":"/codex/run", "workingDirectory":"/codex",
                        "scriptPath":"/codex/s", "arguments":["codex"]}}),
            )]),
        )
        .unwrap();
    assert_eq!(workflow.id.as_str(), "derived");
    assert_eq!(workflow.description.as_deref(), Some("claude base"));
    assert_eq!(workflow.nodes[0].id.as_str(), "claude-step");
    assert_eq!(
        workflow.steps.as_ref().unwrap()[0].node_id.as_str(),
        "claude-step"
    );
    let serialized = serde_json::to_value(&workflow).unwrap();
    assert_eq!(
        serialized["nodes"][0]["nodeFile"],
        "nodes/codex-codex-step.json"
    );
    let node = payload(&nodes, "claude-step");
    assert_eq!(node["id"], "claude-step");
    assert_eq!(node["promptTemplateFile"], "prompts/codex.md");
    assert_eq!(node["command"]["executable"], "/codex/run");
    assert_eq!(node["command"]["workingDirectory"], "/codex");
    assert_eq!(node["command"]["scriptPath"], "/codex/s");
    assert_eq!(node["command"]["arguments"][0], "claude");
}

#[test]
fn derived_description_is_not_rewritten() {
    let declaration = Declaration::from_value(&json!({"workflowId":"derived",
        "description":"about codex",
        "extends":{"workflowId":"base", "stringReplacements":{"codex":"claude"}}}))
    .unwrap()
    .unwrap();
    let (workflow, _) = declaration.apply(&base(&[]), &NodePayloads::new()).unwrap();
    assert_eq!(workflow.description.as_deref(), Some("about codex"));
}

#[test]
fn agent_patch_selects_only_file_backed_agent_nodes() {
    let mut workflow = base(&["agent", "typed", "command", "container", "shell"]);
    let addon =
        serde_json::from_value(json!({"id":"addon", "addon":{"name":"riela/gate"}})).unwrap();
    workflow.nodes.push(addon);
    let declaration = declaration(json!({"workflowId":"base",
        "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus"}}));
    let untouched = [
        (
            "command",
            json!({"command":{"executable":"/bin/true"}, "model":"keep"}),
        ),
        (
            "container",
            json!({"container":{"image":"i"}, "model":"keep"}),
        ),
        ("shell", json!({"nodeType":"command", "model":"keep"})),
    ];
    let mut entries = vec![
        ("agent", agent()),
        ("typed", json!({"nodeType":"agent", "model":"gpt"})),
        ("addon", json!({"model":"keep"})),
    ];
    entries.extend(untouched.clone());
    let (_, nodes) = declaration.apply(&workflow, &payloads(&entries)).unwrap();
    for id in ["agent", "typed"] {
        assert_eq!(payload(&nodes, id)["model"], "opus");
        assert_eq!(payload(&nodes, id)["executionBackend"], "claude-code-agent");
    }
    assert_eq!(payload(&nodes, "agent")["agentSandbox"], "workspace-write");
    assert_eq!(payload(&nodes, "addon")["model"], "keep");
    for (id, original) in untouched {
        assert_eq!(payload(&nodes, id), &original);
    }
}

#[test]
fn node_patch_merges_over_agent_patch_using_rewritten_ids() {
    let declaration = declaration(json!({"workflowId":"base",
        "stringReplacements":{"codex":"claude"},
        "agentNodePatch":{"executionBackend":"claude-code-agent", "model":"opus",
            "effort":"high"},
        "nodePatch":{"claude-one":{"model":"sonnet", "kaibaInstanceId":null},
            "two":{"executionBackend":"official/openai-sdk"}}}));
    let (_, nodes) = declaration
        .apply(
            &base(&["codex-one", "two"]),
            &payloads(&[("codex-one", agent()), ("two", agent())]),
        )
        .unwrap();
    let one = payload(&nodes, "claude-one");
    assert_eq!(one["model"], "sonnet");
    assert_eq!(one["effort"], "high");
    assert_eq!(one["executionBackend"], "claude-code-agent");
    let two = payload(&nodes, "two");
    assert_eq!(two["executionBackend"], "official/openai-sdk");
    assert_eq!(two["model"], "opus");
    // A non-CLI backend without an explicit sandbox mode drops the inherited one.
    assert!(two.get("agentSandbox").is_none());
}

#[test]
fn transformation_errors_fail_closed() {
    let unknown = declaration(json!({"workflowId":"base", "nodePatch":{"missing":{"model":"m"}}}));
    assert!(matches!(
        unknown.apply(&base(&["n"]), &payloads(&[("n", agent())])),
        Err(DerivedError::Patch(PatchError::UnknownNode(_)))
    ));
    let frozen = declaration(json!({"workflowId":"base", "agentNodePatch":{"model":"other"}}));
    assert!(matches!(
        frozen.apply(
            &base(&["n"]),
            &payloads(&[("n", json!({"model":"gpt", "modelFreeze":true}))])
        ),
        Err(DerivedError::Patch(PatchError::FrozenModel(_)))
    ));
    let collide = declaration(json!({"workflowId":"base", "stringReplacements":{"b":"a"}}));
    assert!(matches!(
        collide.apply(&base(&["a", "b"]), &payloads(&[("a", agent()), ("b", agent())])),
        Err(DerivedError::DuplicateNode(id)) if id == "a"
    ));
    assert!(matches!(
        collide.apply(&base(&["a", "b"]), &NodePayloads::new()),
        Err(DerivedError::Graph(_))
    ));
    let empty = declaration(json!({"workflowId":"base", "stringReplacements":{"n":""}}));
    assert!(empty.apply(&base(&["n"]), &NodePayloads::new()).is_err());
}

#[test]
fn declaration_rejects_unknown_keys_and_invalid_values() {
    for (document, path) in [
        (
            json!({"workflowId":"d", "steps":[], "extends":{"workflowId":"b"}}),
            "/steps",
        ),
        (json!({"id":"d", "extends":{"workflowId":"b"}}), "/id"),
        (
            json!({"workflowId":"-d", "extends":{"workflowId":"b"}}),
            "/workflowId",
        ),
        (
            json!({"workflowId":"d", "extends":{}}),
            "/extends/workflowId",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"../b"}}),
            "/extends/workflowId",
        ),
        (
            json!({"workflowId":"d", "description":" ", "extends":{"workflowId":"b"}}),
            "/description",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"b", "other":1}}),
            "/extends/other",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"b", "stringReplacements":[]}}),
            "/extends/stringReplacements",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"b", "stringReplacements":{"":"x"}}}),
            "/extends/stringReplacements",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"b", "stringReplacements":{"a":1}}}),
            "/extends/stringReplacements/a",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"b", "agentNodePatch":[]}}),
            "/extends/agentNodePatch",
        ),
        (
            json!({"workflowId":"d", "extends":{"workflowId":"b", "nodePatch":[]}}),
            "/extends/nodePatch",
        ),
    ] {
        let issues = Declaration::from_value(&document).unwrap_err();
        assert!(
            issues.iter().any(|i| i.path == path),
            "{document}: {issues:?}"
        );
    }
    for patch in [
        json!({"provider":"x"}),
        json!({"model":null}),
        json!({"model":" "}),
        json!({"effort":"max"}),
        json!({"executionBackend":"unknown"}),
        json!({"kaibaInstanceId":""}),
        json!({"kaibaInstanceId":3}),
    ] {
        let document = json!({"workflowId":"d",
            "extends":{"workflowId":"b", "nodePatch":{"n":patch}}});
        let issues = Declaration::from_value(&document).unwrap_err();
        assert_eq!(
            issues[0]
                .path
                .split('/')
                .take(4)
                .collect::<Vec<_>>()
                .join("/"),
            "/extends/nodePatch/n",
            "{document}"
        );
    }
}

#[test]
fn identity_and_detection_distinguish_the_two_forms() {
    let derived = br#"{"workflowId":"d","description":"x","extends":{"workflowId":"b"}}"#;
    assert!(is_derived(derived));
    let identity = authored_identity(derived).unwrap();
    assert_eq!(identity.id.as_str(), "d");
    assert_eq!(identity.description.as_deref(), Some("x"));
    let string_form = br#"{"id":"d","extends":"b"}"#;
    assert!(!is_derived(string_form));
    assert_eq!(Declaration::parse(string_form).unwrap(), None);
    assert_eq!(authored_identity(string_form).unwrap().id.as_str(), "d");
    assert!(authored_identity(b"{}").is_err());
    let duplicate = br#"{"workflowId":"d","extends":{"workflowId":"b","workflowId":"c"}}"#;
    assert!(Declaration::parse(duplicate).is_err());
}

#[test]
fn derived_id_wins_without_validating_the_replaced_base_id() {
    // The replacement would empty the base ID, which is not a valid ID.
    let declaration = declaration(json!({"workflowId":"base",
        "stringReplacements":{"base":""}}));
    let (workflow, nodes) = declaration
        .apply(&base(&["n1"]), &payloads(&[("n1", agent())]))
        .unwrap();
    assert_eq!(workflow.id.as_str(), "derived");
    assert_eq!(workflow.description.as_deref(), Some("codex "));
    // Only the top-level ID is replaced by the derived one.
    assert_eq!(workflow.nodes[0].id.as_str(), "n1");
    assert!(nodes.contains_key(&NodeId::new("n1").unwrap()));
}
