use noko_workflow::validate::{validate_authored_bytes, validate_raw_value};
use serde_json::{Value, json};

#[test]
fn node_registry_fields_are_recognized_on_both_node_lists() {
    for (key, value) in [
        ("nodeFile", json!("node.json")),
        ("nodeRef", json!({"workflowId":"other", "nodeId":"node"})),
        ("execution", json!({"mode":"parallel"})),
        ("repeat", json!({"while":"true"})),
        ("requiredEnvironment", json!(["TOKEN"])),
    ] {
        for list in ["nodes", "nodeRegistry"] {
            let mut node = json!({"id":"n"});
            node[key] = value.clone();
            let mut workflow = json!({"id":"w"});
            workflow[list] = json!([node]);
            assert!(validate_raw_value(&workflow).is_ok(), "{list}.{key}");
        }
    }
}

#[test]
fn node_reference_fields_are_typed_at_the_authored_boundary() {
    for (key, value, invalid) in [
        ("nodeFile", json!("node.json"), json!(12)),
        (
            "nodeRef",
            json!({"workflowId":"other", "nodeId":"node"}),
            json!(false),
        ),
        ("execution", json!({"mode":"parallel"}), json!("bad")),
        ("repeat", json!({"while":"true"}), json!("bad")),
        ("requiredEnvironment", json!(["TOKEN"]), json!([12])),
    ] {
        for list in ["nodes", "nodeRegistry"] {
            let mut node = json!({"id":"n"});
            if !matches!(key, "nodeFile" | "nodeRef") && list == "nodes" {
                node["nodeFile"] = json!("node.json");
            }
            node[key] = value.clone();
            let mut workflow = json!({"id":"w"});
            workflow[list] = json!([node.clone()]);
            assert!(
                validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).is_ok(),
                "{list}.{key}"
            );
            node[key] = invalid.clone();
            workflow[list] = json!([node]);
            assert!(
                validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).is_err(),
                "{list}.{key}"
            );
        }
    }
}

#[test]
fn upstream_execution_fields_are_explicitly_rejected() {
    for (section, key, value) in [
        ("defaults", "agentPromptMaxBytes", json!(100)),
        ("steps", "stepFile", json!("step.json")),
        ("steps", "promptVariant", json!("short")),
        ("steps", "deadlineMs", json!(1000)),
    ] {
        let mut workflow = json!({"id":"w"});
        match section {
            "root" => workflow[key] = value,
            "defaults" => workflow["defaults"] = json!({key:value}),
            _ => workflow["steps"] = json!([{ "id":"s", "nodeId":"n", key:value }]),
        }
        let issues = validate_raw_value(&workflow).unwrap_err();
        assert!(
            issues
                .iter()
                .any(|i| i.code == "unsupportedUpstreamField" && i.path.ends_with(key)),
            "{section}.{key}: {issues:?}"
        );
    }
}

#[test]
fn step_loop_and_failure_policy_are_applied_upstream_fields() {
    let workflow = json!({"id":"w", "steps":[
        {"id":"s", "nodeId":"n", "failurePolicy":"advisory", "loop":{"role":"gate"},
         "transitions":[{"toStepId":"t"}]},
        {"id":"t", "nodeId":"n", "failurePolicy":"fail", "loop":{}}
    ]});
    assert!(validate_raw_value(&workflow).is_ok());
}

#[test]
fn upstream_node_role_and_payload_providers_report_reasons() {
    use noko_workflow::model::{NodeId, WorkflowDefinition};
    use noko_workflow::validate::{
        DefaultValidator, NodePayloads, PluginCatalog, ValidationContext,
    };
    for key in ["provider", "providerProxy"] {
        let source =
            serde_json::from_value(json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let payloads = NodePayloads::from([(NodeId::new("n").unwrap(), json!({key:{}}))]);
        let issues = DefaultValidator
            .validate_with_payloads(definition, &payloads, &context)
            .unwrap_err();
        assert!(issues.iter().any(|i| i.path == format!("/payloads/n/{key}") && i.code == "unsupportedUpstreamField" && i.message == "upstream provider configuration affects execution and is not implemented by this runtime"));
    }
}

#[test]
fn riela_defaults_are_validated_and_materialized() {
    use noko_workflow::model::WorkflowDefinition;
    use noko_workflow::validate::{DefaultValidator, PluginCatalog, ValidationContext};
    for root in [json!({}), json!({"maxLoopIterations":3})] {
        let mut workflow = json!({"id":"w", "defaults":{"nodeTimeoutMs":1000, "timeoutMs":1000, "maxLoopIterations":3}, "nodes":[{"id":"n", "kind":"agent"}]});
        workflow
            .as_object_mut()
            .unwrap()
            .extend(root.as_object().unwrap().clone());
        let source = validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        assert_eq!(definition.authored().attributes["maxLoopIterations"], 3);
        assert_eq!(definition.authored().defaults.attributes["timeoutMs"], 1000);
        let catalog = PluginCatalog::default();
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap();
    }
    for workflow in [
        json!({"id":"w", "defaults":{"nodeTimeoutMs":1, "timeoutMs":2}}),
        json!({"id":"w", "defaults":{"maxLoopIterations":1}, "maxLoopIterations":2}),
    ] {
        let issues = validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).unwrap_err();
        assert!(issues.iter().any(|i| i.code == "conflictingDefaults"));
    }
    for key in ["nodeTimeoutMs", "maxLoopIterations"] {
        for value in [json!(-1), json!(1.5), json!("1")] {
            let workflow = json!({"id":"w", "defaults":{key:value}});
            let issues =
                validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).unwrap_err();
            assert!(issues.iter().any(|i| i.code == "type"));
        }
    }
}

#[test]
fn strict_unknown_fields_use_stable_code_and_wording() {
    let issues = validate_authored_bytes(br#"{"id":"w","unexpected":true}"#).unwrap_err();
    assert!(issues.iter().any(|i| i.path == "/unexpected"
        && i.code == "unsupported"
        && i.message == "unknown field"));
    let bad: Value = json!({"id":"w", "nodes":"not an array"});
    assert!(
        validate_raw_value(&bad)
            .unwrap_err()
            .iter()
            .any(|i| i.code == "type")
    );
}

#[test]
fn nested_memory_declarations_are_strict_and_typed() {
    for list in ["nodes", "nodeRegistry"] {
        for memory in [
            json!(42),
            json!({"id":"m", "extra":true}),
            json!({"id":"m", "defaultLimit":"bad"}),
        ] {
            let mut workflow = json!({"id":"w"});
            workflow[list] = json!([{"id":"n", "kind":"agent", "memories":[memory]}]);
            assert!(
                validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).is_err(),
                "{list}"
            );
        }
    }
}

#[test]
fn node_input_filters_reject_bad_elements_and_unknown_keys() {
    for filter in [
        json!(42),
        json!({"kind":"telegram", "expression":"true", "extra":true}),
        json!({"kind":12}),
    ] {
        let workflow =
            json!({"id":"w", "nodes":[{"id":"n", "kind":"agent", "inputFilters":[filter]}]});
        assert!(validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).is_err());
    }
}

#[test]
fn payload_and_materialized_workflow_unknown_messages_are_stable() {
    use noko_workflow::model::{NodeId, WorkflowDefinition};
    use noko_workflow::validate::{
        DefaultValidator, NodePayloads, PluginCatalog, ValidationContext,
    };
    let source = serde_json::from_value(
        json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}], "mystery":true}),
    )
    .unwrap();
    let definition = WorkflowDefinition::materialize(source).unwrap();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let payloads = NodePayloads::from([(NodeId::new("n").unwrap(), json!({"mystery":true}))]);
    let issues = DefaultValidator
        .validate_with_payloads(definition, &payloads, &context)
        .unwrap_err();
    for path in ["/mystery", "/payloads/n/mystery"] {
        assert!(
            issues
                .iter()
                .any(|i| i.path == path && i.code == "unsupported" && i.message == "unknown field"),
            "{path}: {issues:?}"
        );
    }
}

#[test]
fn defaults_only_settings_are_unknown_on_typed_steps() {
    use noko_workflow::model::WorkflowDefinition;
    use noko_workflow::validate::{DefaultValidator, PluginCatalog, ValidationContext};
    let catalog = PluginCatalog::default();
    for key in ["nodeTimeoutMs", "maxLoopIterations"] {
        for value in [json!(1), json!("invalid")] {
            let workflow = json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}],
                "steps":[{"id":"s", "nodeId":"n", key:value}]});
            let definition =
                WorkflowDefinition::materialize(serde_json::from_value(workflow).unwrap()).unwrap();
            let issues = DefaultValidator
                .validate(
                    definition,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    },
                )
                .unwrap_err();
            let path = format!("/steps/0/{key}");
            assert!(
                issues
                    .iter()
                    .any(|issue| issue.path == path && issue.code == "unknownKey"),
                "{issues:?}"
            );
        }
    }
}

#[test]
fn step_roles_accept_upstream_values_and_reject_unknown() {
    for role in ["manager", "worker"] {
        let workflow = json!({"id":"w", "steps":[{"id":"s", "nodeId":"n", "role":role}]});
        assert!(validate_raw_value(&workflow).is_ok());
    }
    let workflow = json!({"id":"w", "steps":[{"id":"s", "nodeId":"n", "role":"reviewGate"}]});
    assert!(
        validate_raw_value(&workflow)
            .unwrap_err()
            .iter()
            .any(|issue| issue.path == "/steps/0/role")
    );
}

#[test]
fn step_description_and_node_role_are_accepted() {
    use noko_workflow::validate::validate_authored_bytes;
    let workflow = json!({"id":"w", "nodes":[{"id":"n", "nodeFile":"node.json", "role":"worker"}],
        "steps":[{"id":"s", "nodeId":"n", "description":"work"}]});
    assert!(validate_authored_bytes(&serde_json::to_vec(&workflow).unwrap()).is_ok());
    let mut nullable = workflow.clone();
    nullable["nodes"][0]["role"] = json!(null);
    nullable["steps"][0]["role"] = json!(null);
    nullable["steps"][0]["description"] = json!(null);
    assert!(validate_authored_bytes(&serde_json::to_vec(&nullable).unwrap()).is_ok());
    let mut invalid = workflow.clone();
    invalid["nodes"][0]["role"] = json!("unknown");
    assert!(validate_raw_value(&invalid).is_err());
    invalid = workflow;
    invalid["steps"][0]["description"] = json!(7);
    assert!(validate_authored_bytes(&serde_json::to_vec(&invalid).unwrap()).is_err());
}

#[test]
fn unresolved_derived_workflow_reports_a_concrete_reason() {
    let issues = validate_raw_value(&json!({"workflowId":"derived",
        "extends":{"workflowId":"base", "stringReplacements":{"a":"b"}}}))
    .unwrap_err();
    assert!(
        issues
            .iter()
            .any(|issue| issue.path == "/extends" && issue.code == "unresolvedInheritance")
    );
    let issues = validate_raw_value(&json!({"workflowId":"derived",
        "extends":{"workflowId":"base", "unknown":true}}))
    .unwrap_err();
    assert!(
        issues
            .iter()
            .any(|issue| issue.path == "/extends/unknown" && issue.code == "invalidInheritance")
    );
}

#[test]
fn fanout_concurrency_requires_a_positive_integer() {
    for value in [json!(1), json!(3)] {
        assert!(
            validate_raw_value(&json!({"id":"w", "defaults":{"fanoutConcurrency":value}})).is_ok()
        );
    }
    for value in [json!(0), json!(-1), json!(1.5), json!("2")] {
        assert!(
            validate_raw_value(&json!({"id":"w", "defaults":{"fanoutConcurrency":value}})).is_err()
        );
    }
}

#[test]
fn container_runtime_default_is_accepted_by_workflow_validation() {
    use noko_workflow::{
        model::WorkflowDefinition,
        validate::{DefaultValidator, NodePayloads, ValidationContext},
    };
    let authored = validate_authored_bytes(
        &serde_json::to_vec(&json!({
            "id": "w",
            "defaults": {"containerRuntime": {"runnerKind": "docker"}},
            "nodes": [{"id": "n", "kind": "command"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let definition = WorkflowDefinition::materialize(authored).unwrap();
    let catalog = noko_workflow::plugin::PluginCatalog::default();
    let issues = DefaultValidator
        .validate_with_payloads(
            definition,
            &NodePayloads::new(),
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .err()
        .unwrap_or_default();
    assert!(
        issues
            .iter()
            .all(|issue| !issue.path.contains("containerRuntime")),
        "{issues:?}"
    );
}
