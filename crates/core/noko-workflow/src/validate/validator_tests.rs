use super::*;
use serde_json::json;
#[test]
fn session_inheritance_requires_reuse_and_known_step() {
    let make = |policy| {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n","kind":"agent"}], "steps":[{"id":"s","nodeId":"n","sessionPolicy":policy}]})).unwrap();
        crate::model::WorkflowDefinition::materialize(source).unwrap()
    };
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    assert!(
        DefaultValidator
            .validate(
                make(json!({"mode":"reuse","inheritFromStepId":"s"})),
                &context
            )
            .is_ok()
    );
    assert!(
        DefaultValidator
            .validate(
                make(json!({"mode":"reuse","inheritFromStepId":"missing"})),
                &context
            )
            .is_err()
    );
    assert!(
        DefaultValidator
            .validate(
                make(json!({"mode":"new","inheritFromStepId":"s"})),
                &context
            )
            .is_err()
    );
}
/// Riela 1ef4e014 rejects exactly these `sessionPolicy` shapes, on a step or on a node.
#[test]
fn session_policy_shapes_match_riela() {
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let accepted = |policy: serde_json::Value, on_node: bool| {
        let (node, step) = if on_node {
            (
                json!({"id":"n","kind":"agent","sessionPolicy":policy}),
                json!({"id":"s","nodeId":"n"}),
            )
        } else {
            (
                json!({"id":"n","kind":"agent"}),
                json!({"id":"s","nodeId":"n","sessionPolicy":policy}),
            )
        };
        let source =
            serde_json::from_value(json!({"id":"demo","nodes":[node],"steps":[step]})).unwrap();
        DefaultValidator
            .validate(
                crate::model::WorkflowDefinition::materialize(source).unwrap(),
                &context,
            )
            .is_ok()
    };
    for on_node in [false, true] {
        for policy in [
            json!({}),
            json!({"mode":"new"}),
            json!({"mode":"reuse"}),
            json!({"mode":"reuse","inheritFromStepId":"s"}),
            // Riela trims the inherited id before it looks the step up.
            json!({"mode":"reuse","inheritFromStepId":" s "}),
        ] {
            assert!(accepted(policy.clone(), on_node), "{policy} node={on_node}");
        }
        for policy in [
            json!({"mode":"reuse","inheritFromStepId":"other"}),
            json!({"mode":"reuse","inheritFromStepId":""}),
            json!({"mode":"reuse","inheritFromStepId":"  "}),
            json!({"mode":"reuse","inheritFromStepId":1}),
            json!({"inheritFromStepId":"s"}),
            json!({"mode":"new","inheritFromStepId":"s"}),
            json!({"mode":"later"}),
            json!({"mode":"reuse","extra":true}),
            json!("reuse"),
        ] {
            assert!(
                !accepted(policy.clone(), on_node),
                "{policy} node={on_node}"
            );
        }
    }
}
#[test]
fn agent_conditional_label_requires_declared_payload_schema() {
    let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n", "label":"ready"}}]})).unwrap();
    let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
    let node = crate::model::NodeId::new("n").unwrap();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    assert!(
        DefaultValidator
            .validate(definition.clone(), &context)
            .is_err()
    );
    let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent", "jsonSchema":{"type":"object"}}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n", "label":"ready"}}]})).unwrap();
    assert!(
        DefaultValidator
            .validate(
                crate::model::WorkflowDefinition::materialize(source).unwrap(),
                &context
            )
            .is_ok()
    );
    let invalid = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent", "jsonSchemaFrom":"not-a-pointer"}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n", "label":"ready"}}]})).unwrap();
    assert!(
        DefaultValidator
            .validate(
                crate::model::WorkflowDefinition::materialize(invalid).unwrap(),
                &context
            )
            .is_err()
    );
    let payload = |output| NodePayloads::from([(node.clone(), json!({"output":output}))]);
    assert!(
        DefaultValidator
            .validate_with_payloads(definition.clone(), &payload(json!({})), &context)
            .is_err()
    );
    assert!(
        DefaultValidator
            .validate_with_payloads(
                definition.clone(),
                &payload(json!({"jsonSchema":{"type":"object"}})),
                &context
            )
            .is_ok()
    );
    assert!(
        DefaultValidator
            .validate_with_payloads(
                definition.clone(),
                &payload(json!({"jsonSchemaFrom":"/schema"})),
                &context
            )
            .is_ok()
    );
    assert!(
        DefaultValidator
            .validate_with_payloads(
                definition,
                &payload(json!({"jsonSchema":{"properties":{"handover":{}}}})),
                &context
            )
            .is_err()
    );
}
#[test]
fn entry_modes_are_exclusive() {
    assert!(validate_entry_modes(false, false, false).is_ok());
    assert!(validate_entry_modes(true, false, false).is_ok());
    assert!(validate_entry_modes(false, true, false).is_ok());
    assert!(validate_entry_modes(false, false, true).is_ok());
    assert!(validate_entry_modes(true, true, false).is_err());
    assert!(validate_entry_modes(false, true, true).is_err());
}
#[test]
fn fanout_transition_checks_dependency_graph() {
    let make = |branches| {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"}], "transitions":[{"fromStepId":"n1","target":{"kind":"fanout","targetStepId":"n1","joinStepId":"n1","fanoutDecl":{"groupId":"g", "itemsFrom":"/items", "branches":branches}}}]})).unwrap();
        crate::model::WorkflowDefinition::materialize(source).unwrap()
    };
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    assert!(
        DefaultValidator
            .validate(
                make(json!([{"id":"a"},{"id":"b","dependsOn":["a"]}])),
                &context
            )
            .is_ok()
    );
    assert!(
        DefaultValidator
            .validate(
                make(json!([{"id":"a","dependsOn":["b"]},{"id":"b","dependsOn":["a"]}])),
                &context
            )
            .is_err()
    );
}
#[test]
fn dynamic_transition_checks_static_policy() {
    let make = |max_iterations| {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"}], "transitions":[{"fromStepId":"n1","target":{"kind":"dynamicWorkflow","policy":{"maxIterations":max_iterations}}}]})).unwrap();
        crate::model::WorkflowDefinition::materialize(source).unwrap()
    };
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    assert!(DefaultValidator.validate(make(1), &context).is_ok());
    assert!(DefaultValidator.validate(make(0), &context).is_err());
}

#[test]
fn agent_workflow_and_semantic_exclusions() {
    let context = ValidationContext {
        catalog: &PluginCatalog::default(),
        actions: &[],
    };
    let make = |node| {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[node]})).unwrap();
        crate::model::WorkflowDefinition::materialize(source).unwrap()
    };
    let agent =
        make(json!({"id":"n1", "kind":"agent", "stallRecovery":{"stallThresholdSeconds":120}}));
    assert!(DefaultValidator.validate(agent, &context).is_ok());
    for node in [
        json!({"id":"n1", "kind":"projection", "placement":"remote"}),
        json!({"id":"n1", "kind":"agent", "nativeStructuredOutput":true, "sessionPolicy":{"mode":"reuse"}}),
        json!({"id":"n1", "kind":"agent", "jsonSchema":{}, "jsonSchemaFrom":"x"}),
        json!({"id":"n1", "kind":"agent", "jsonSchema":{"properties":{"handover":{"type":"string"}}}}),
        json!({"id":"n1", "kind":"agent", "timeoutMs":30.0}),
    ] {
        assert!(DefaultValidator.validate(make(node), &context).is_err());
    }
    let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1", "kind":"agent"}], "transitions":[{"fromStepId":"n1", "target":{"kind":"local", "toStepId":"n1", "condition":"payload.ok == true"}}]})).unwrap();
    assert!(
        DefaultValidator
            .validate(
                crate::model::WorkflowDefinition::materialize(source).unwrap(),
                &context
            )
            .is_ok()
    );
}
#[test]
fn supplied_payloads_are_checked_against_nodes() {
    let context = ValidationContext {
        catalog: &PluginCatalog::default(),
        actions: &[],
    };
    let source =
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1", "kind":"agent"}]}))
            .unwrap();
    let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
    let id = crate::model::NodeId::new("n1").unwrap();
    let valid = NodePayloads::from([(id.clone(), json!({"prompt":"do work", "variables":{}}))]);
    assert!(
        DefaultValidator
            .validate_with_payloads(definition.clone(), &valid, &context)
            .is_ok()
    );
    let bad = NodePayloads::from([(id, json!({"prompt":false}))]);
    assert!(
        DefaultValidator
            .validate_with_payloads(definition.clone(), &bad, &context)
            .is_err()
    );
    let missing = NodePayloads::from([(crate::model::NodeId::new("missing").unwrap(), json!({}))]);
    assert!(
        DefaultValidator
            .validate_with_payloads(definition, &missing, &context)
            .is_err()
    );
}
#[test]
fn rejects_unsupported_output_schema_keywords() {
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let source =
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap();
    let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
    let payloads = NodePayloads::from([(
        crate::model::NodeId::new("n").unwrap(),
        json!({"output":{"jsonSchema":{"not":{}}}}),
    )]);
    assert!(
        DefaultValidator
            .validate_with_payloads(definition, &payloads, &context)
            .is_err()
    );
}

#[test]
fn supported_plugin_is_bound_and_unknown_node_fields_fail_closed() {
    let id = crate::model::PluginId::new("noko/test").unwrap();
    let catalog = PluginCatalog {
        allowed: std::collections::BTreeSet::from([id]),
    };
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let make = |node| {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[node]})).unwrap();
        crate::model::WorkflowDefinition::materialize(source).unwrap()
    };
    let accepted = DefaultValidator
        .validate(
            make(json!({"id":"n1", "kind":"plugin", "pluginId":"noko/test"})),
            &context,
        )
        .unwrap();
    assert!(matches!(
        accepted.steps[0].plugin_target,
        Some(AuthorizedPluginTarget::BuiltIn { .. })
    ));
    assert!(DefaultValidator.validate(make(json!({"id":"n1", "kind":"plugin", "pluginId":"noko/test", "sandbox":{}, "container":{}})), &context).is_err());
}

#[test]
fn legacy_registry_agent_payload_preserves_model_for_worker_policy() {
    let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "nodeFile":"node.json"}], "steps":[{"id":"s", "nodeId":"n", "role":"worker"}]})).unwrap();
    let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
    let context = ValidationContext {
        catalog: &PluginCatalog::default(),
        actions: &[],
    };
    let id = crate::model::NodeId::new("n").unwrap();
    for payload in [
        json!({"executionBackend":"codex-agent", "model":"other"}),
        json!({"nodeType":null, "executionBackend":"codex-agent", "model":"other"}),
    ] {
        let validated = DefaultValidator
            .validate_with_payloads(
                definition.clone(),
                &NodePayloads::from([(id.clone(), payload)]),
                &context,
            )
            .unwrap();
        assert_eq!(validated.steps[0].agent_model.as_deref(), Some("other"));
    }
}

#[test]
fn package_metadata_is_accepted_without_affecting_execution() {
    let source = validate_authored_bytes(&serde_json::to_vec(&json!({"id":"demo", "metadata":{"rielaPackage":{"title":"example"}}, "nodes":[{"id":"n", "kind":"agent"}]})).unwrap()).unwrap();
    let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
    let context = ValidationContext {
        catalog: &PluginCatalog::default(),
        actions: &[],
    };
    assert!(DefaultValidator.validate(definition, &context).is_ok());
}

#[test]
fn null_package_metadata_is_accepted() {
    let source = validate_authored_bytes(
        &serde_json::to_vec(
            &json!({"id":"demo", "metadata":null, "nodes":[{"id":"n", "kind":"agent"}]}),
        )
        .unwrap(),
    )
    .unwrap();
    let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
    let context = ValidationContext {
        catalog: &PluginCatalog::default(),
        actions: &[],
    };
    assert!(DefaultValidator.validate(definition, &context).is_ok());
}
