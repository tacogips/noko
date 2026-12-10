//! Node field and policy validation.

use super::{ValidationIssue, issue};
use serde_json::Value;

pub(super) fn node_attributes(node: &crate::model::NodeKind) -> &serde_json::Map<String, Value> {
    match node {
        crate::model::NodeKind::Agent(value) => &value.attributes,
        crate::model::NodeKind::Command(value) => &value.attributes,
        crate::model::NodeKind::Container(value) => &value.attributes,
        crate::model::NodeKind::Plugin(value) => &value.attributes,
        crate::model::NodeKind::Projection(value) => &value.attributes,
        crate::model::NodeKind::Sleep(value) => &value.attributes,
        crate::model::NodeKind::Registry(value) => &value.attributes,
    }
}

fn container_sandboxed(attrs: &serde_json::Map<String, Value>) -> bool {
    attrs
        .get("sandbox")
        .and_then(|sandbox| sandbox.get("backend"))
        .and_then(Value::as_str)
        == Some("container")
}

pub(super) fn schema_sources<'a>(
    node: &'a crate::model::NodeKind,
    payload: Option<&'a Value>,
) -> (Option<&'a Value>, Option<&'a Value>) {
    let attrs = node_attributes(node);
    let output = payload
        .and_then(|payload| payload.get("output"))
        .or_else(|| attrs.get("outputSchema"));
    let schema = output
        .and_then(|output| output.get("jsonSchema"))
        .or_else(|| attrs.get("jsonSchema"));
    let from = output
        .and_then(|output| output.get("jsonSchemaFrom"))
        .or_else(|| attrs.get("jsonSchemaFrom"));
    (schema, from)
}

pub(super) fn validate_payload_output(
    output: &Value,
    path: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    let Some(fields) = output.as_object() else {
        issues.push(issue(path, "type", "output must be an object"));
        return;
    };
    for (key, value) in fields {
        let field = format!("{path}/{key}");
        let valid = match key.as_str() {
            "description" | "jsonSchemaFrom" => value.is_string(),
            "jsonSchema" => value.is_object(),
            "projection" => {
                serde_json::from_value::<crate::model::OutputProjection>(value.clone()).is_ok()
            }
            "deliverables" => {
                serde_json::from_value::<crate::handover::DeliverableProjection>(value.clone())
                    .is_ok()
            }
            "maxValidationAttempts" => value.as_u64().is_some_and(|value| value > 0),
            "nativeStructuredOutput" => value.is_boolean(),
            _ => {
                issues.push(issue(&field, "unknownKey", "unknown output contract field"));
                continue;
            }
        };
        if !valid {
            issues.push(issue(&field, "type", "invalid output contract field type"));
        }
    }
    if let Some(pointer) = fields.get("jsonSchemaFrom").and_then(Value::as_str)
        && (pointer.is_empty()
            || pointer.len() > 1024
            || pointer.chars().any(char::is_control)
            || crate::fanout::validate_pointer(pointer).is_err())
    {
        issues.push(issue(
            &format!("{path}/jsonSchemaFrom"),
            "invalidPointer",
            "schema source must be a nonempty JSON pointer",
        ));
    }
    if fields
        .get("jsonSchema")
        .and_then(|schema| schema.get("properties"))
        .and_then(Value::as_object)
        .is_some_and(|properties| properties.contains_key("handover"))
    {
        issues.push(issue(
            &format!("{path}/jsonSchema"),
            "reservedOutput",
            "handover is a reserved output property",
        ));
    }
    if let Some(schema) = fields.get("jsonSchema")
        && let Err(mut error) = super::validate_output_schema(schema)
    {
        error.path = format!("{path}{}", error.path);
        issues.push(error);
    }
    if fields
        .get("nativeStructuredOutput")
        .and_then(Value::as_bool)
        == Some(true)
    {
        if !fields.contains_key("jsonSchema") && !fields.contains_key("jsonSchemaFrom") {
            issues.push(issue(
                path,
                "missingSchema",
                "native structured output requires a schema",
            ));
        }
        if fields.contains_key("jsonSchema") && fields.contains_key("jsonSchemaFrom") {
            issues.push(issue(
                path,
                "conflictingSchema",
                "native structured output requires one schema source",
            ));
        }
    }
}

pub(super) fn validate_settings(
    attrs: &serde_json::Map<String, Value>,
    path: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    for (key, value) in attrs {
        let field = format!("{path}/{key}");
        let valid = match key.as_str() {
            "description" if path.starts_with("/steps/") => value.is_null() || value.is_string(),
            "timeoutMs" => value.as_u64().is_some(),
            // Values are checked by `step_policy::check`.
            "loop" | "failurePolicy" if path.starts_with("/steps/") => true,
            "stallTimeoutMs" if path.starts_with("/steps/") => {
                value.as_u64().is_some_and(|n| n > 0)
            }
            "fanoutConcurrency" if path == "/defaults" => value
                .as_u64()
                .is_some_and(|n| n > 0 && usize::try_from(n).is_ok()),
            "supervision" if path == "/defaults" => value.as_object().is_some_and(|map| {
                map.iter().all(|(key, value)| {
                    matches!(key.as_str(), "monitorIntervalMs" | "stallTimeoutMs")
                        && value.as_u64().is_some_and(|n| n > 0)
                })
            }),
            "nodeTimeoutMs" | "maxLoopIterations" if path == "/defaults" => {
                value.as_u64().is_some()
            }
            // An unusable value is reported when a container node is prepared.
            "containerRuntime" if path == "/defaults" => true,
            "backend" | "placement" => value.is_string() || value.is_object(),
            "sessionPolicy" | "retry" | "handover" => value.is_object(),
            "inputFilters" => value.is_object() || value.is_array(),
            "memories" => {
                serde_json::from_value::<Vec<crate::model::MemoryDeclaration>>(value.clone())
                    .is_ok()
            }
            _ => {
                issues.push(issue(&field, "unknownKey", "unknown policy setting"));
                continue;
            }
        };
        if !valid {
            issues.push(issue(&field, "type", "invalid policy setting type"));
        }
        if key == "placement" && value.is_object() {
            match serde_json::from_value::<crate::placement::Placement>(value.clone()) {
                Ok(placement) => {
                    if let Err(error) = crate::placement::validate_placement(&placement) {
                        issues.push(issue(&field, "invalidPlacement", &error.to_string()));
                    }
                }
                Err(error) => issues.push(issue(&field, "invalidPlacement", &error.to_string())),
            }
        }
        if key == "inputFilters" {
            let filters: Vec<&Value> = match value {
                Value::Array(values) => values.iter().collect(),
                Value::Object(_) => vec![value],
                _ => vec![],
            };
            for (index, filter) in filters.into_iter().enumerate() {
                match serde_json::from_value::<crate::inputfilter::InputFilter>(filter.clone()) {
                    Ok(filter) => {
                        if let Err(error) = crate::inputfilter::validate_input_filter(&filter) {
                            issues.push(issue(
                                &format!("{field}/{index}"),
                                "invalidField",
                                &error.to_string(),
                            ));
                        }
                    }
                    Err(error) => issues.push(issue(
                        &format!("{field}/{index}"),
                        "invalidField",
                        &error.to_string(),
                    )),
                }
            }
        }
        if key == "sessionPolicy"
            && let Some(object) = value.as_object()
        {
            for (name, value) in object {
                let valid = match name.as_str() {
                    "mode" => matches!(value.as_str(), Some("new" | "reuse")),
                    "inheritFromStepId" => {
                        value.as_str().is_some_and(|value| !value.trim().is_empty())
                    }
                    _ => {
                        issues.push(issue(
                            &format!("{field}/{name}"),
                            "unknownKey",
                            "unknown session policy field",
                        ));
                        continue;
                    }
                };
                if !valid {
                    issues.push(issue(
                        &format!("{field}/{name}"),
                        "type",
                        "invalid session policy field type",
                    ));
                }
            }
            if object.contains_key("inheritFromStepId")
                && object.get("mode").and_then(Value::as_str) != Some("reuse")
            {
                issues.push(issue(
                    &format!("{field}/inheritFromStepId"),
                    "invalidField",
                    "session inheritance requires reuse mode",
                ));
            }
        }
        if key == "retry" && value.is_object() {
            match serde_json::from_value::<crate::retry::RetryPolicy>(value.clone()) {
                Ok(policy) => {
                    if let Err(error) = crate::retry::validate_retry_policy(&policy) {
                        issues.push(issue(&field, "invalidField", &error.to_string()));
                    }
                }
                Err(error) => issues.push(issue(&field, "invalidField", &error.to_string())),
            }
        }
    }
}

pub(super) fn validate_node(
    node: &crate::model::NodeKind,
    path: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    if let crate::model::NodeKind::Registry(reference) = node {
        if reference
            .node_file
            .as_ref()
            .is_some_and(|file| file.trim().is_empty())
            || usize::from(reference.node_file.is_some())
                + usize::from(reference.node_ref.is_some())
                + usize::from(reference.plugin.is_some())
                > 1
        {
            issues.push(issue(
                path,
                "invalidReference",
                "registry node source is invalid or ambiguous",
            ));
        }
        if let Some(plugin) = &reference.plugin {
            validate_node(
                &crate::model::NodeKind::Plugin(plugin.clone()),
                &format!("{path}/plugin"),
                issues,
            );
        }
        if let Some(repeat) = &reference.repeat
            && (crate::expr::validate_expression(&repeat.condition).is_err()
                || repeat.max_iterations.is_some_and(|n| n <= 0))
        {
            issues.push(issue(
                &format!("{path}/repeat"),
                "invalidRepeat",
                "invalid registry repeat policy",
            ));
        }
        for (index, filter) in reference.input_filters.iter().enumerate() {
            if let Err(error) = crate::inputfilter::validate_input_filter(filter) {
                issues.push(issue(
                    &format!("{path}/inputFilters/{index}"),
                    "invalidField",
                    &error.to_string(),
                ));
            }
        }
        return;
    }
    let attrs = node_attributes(node);
    let direct_schema: serde_json::Map<String, Value> = attrs
        .iter()
        .filter(|(key, _)| {
            matches!(
                key.as_str(),
                "jsonSchema" | "jsonSchemaFrom" | "nativeStructuredOutput"
            )
        })
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    if !direct_schema.is_empty() {
        validate_payload_output(&Value::Object(direct_schema), path, issues);
    }
    if let Some(output) = attrs.get("outputSchema") {
        validate_payload_output(output, &format!("{path}/outputSchema"), issues);
    }
    if !matches!(node, crate::model::NodeKind::Plugin(_))
        && (attrs.contains_key("config")
            || attrs.contains_key("inputs")
            || attrs.contains_key("env"))
    {
        issues.push(issue(
            path,
            "invalidField",
            "plugin config and inputs require a plugin node",
        ));
    }
    for (key, value) in attrs {
        let field = format!("{path}/{key}");
        let valid = match key.as_str() {
            // D-P11-BUNDLE-CMD: an inline container command declares the same
            // execution object as a `nodeFile` command. Host commands do not.
            "command" if value.is_object() && container_sandboxed(attrs) => {
                crate::model::decode_command(value.clone()).is_ok()
            }
            "prompt" | "command" | "image" | "version" | "integrityDigest" | "jsonSchemaFrom" => {
                value.is_string()
            }
            "args" | "locks" => value.is_array(),
            "inputFilters" => value.is_object() || value.is_array(),
            "memories" => {
                serde_json::from_value::<Vec<crate::model::MemoryDeclaration>>(value.clone())
                    .is_ok()
            }
            "timeoutMs" | "durationSeconds" => value.as_u64().is_some(),
            "sandbox" => serde_json::from_value::<crate::instance::sandbox::Sandbox>(value.clone())
                .is_ok_and(|sandbox| sandbox.validate().is_ok()),
            "container" => {
                value.as_str() == Some("default")
                    || value.as_object().is_some_and(|settings| {
                        (!settings.contains_key("runtime") && !settings.contains_key("profile"))
                            || crate::model::decode_container(value.clone()).is_ok()
                    })
            }
            "sessionPolicy" | "retry" | "handover" | "jsonSchema" | "outputSchema" | "config"
            | "inputs" | "env" => value.is_object(),
            "agentSandbox" => {
                serde_json::from_value::<crate::instance::AgentSandbox>(value.clone()).is_ok()
            }
            "agentToolPolicy" | "toolPolicy" => {
                serde_json::from_value::<crate::model::AgentToolPolicy>(value.clone()).is_ok()
            }
            "backend" | "placement" => value.is_string() || value.is_object(),
            "nativeStructuredOutput" => value.is_boolean(),
            _ => {
                issues.push(issue(&field, "unknownKey", "unknown node setting"));
                continue;
            }
        };
        if !valid {
            issues.push(issue(&field, "type", "invalid node setting type"));
        }
    }
    let inherited: serde_json::Map<String, Value> = attrs
        .iter()
        .filter(|(key, _)| {
            matches!(
                key.as_str(),
                "sessionPolicy"
                    | "retry"
                    | "handover"
                    | "inputFilters"
                    | "memories"
                    | "backend"
                    | "placement"
                    | "timeoutMs"
            )
        })
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    validate_settings(&inherited, path, issues);
    if matches!(node, crate::model::NodeKind::Plugin(_))
        && attrs.contains_key("sandbox")
        && attrs.contains_key("container")
    {
        issues.push(issue(
            path,
            "incompatiblePolicy",
            "plugin sandbox and container cannot be combined",
        ));
    }
    if attrs.contains_key("image")
        && attrs.get("container").is_some_and(|container| {
            container.as_str() == Some("default") || container["runtime"] == "default"
        })
    {
        issues.push(issue(
            path,
            "incompatiblePolicy",
            "default container cannot specify an override",
        ));
    }
    if attrs.contains_key("jsonSchema") && attrs.contains_key("jsonSchemaFrom") {
        issues.push(issue(
            path,
            "conflictingSchema",
            "schema and schema source cannot be combined",
        ));
    }
    if attrs
        .get("jsonSchema")
        .and_then(|schema| schema.get("properties"))
        .and_then(Value::as_object)
        .is_some_and(|properties| properties.contains_key("handover"))
    {
        issues.push(issue(
            path,
            "reservedOutput",
            "handover is a reserved output property",
        ));
    }
}

#[cfg(test)]
mod container_selection_tests {
    use crate::model::{NodeId, WorkflowDefinition};
    use crate::plugin::{PluginCatalog, ValidationContext};
    use crate::validate::{DefaultValidator, NodePayloads};
    use serde_json::json;

    #[test]
    fn workflow_boundary_admits_default_container_and_rejects_hidden_overrides() {
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let definitions = |node| {
            let source = serde_json::from_value(json!({"id":"w", "nodes":[node]})).unwrap();
            WorkflowDefinition::materialize(source).unwrap()
        };
        let node = |container| json!({"id":"n","kind":"container","container":container});
        assert!(
            DefaultValidator
                .validate(definitions(node(json!("default"))), &context)
                .is_ok()
        );
        assert!(
            DefaultValidator
                .validate(
                    definitions(node(json!({
                        "runtime":"default","image":"shadowed:local"
                    }))),
                    &context
                )
                .is_err()
        );

        assert!(
            DefaultValidator
                .validate(
                    definitions(json!({
                        "id":"n","kind":"container","container":"default","image":"shadowed:local"
                    })),
                    &context
                )
                .is_err()
        );

        let definition = definitions(json!({"id":"n","kind":"container"}));
        for (container, valid) in [
            (json!("default"), true),
            (
                json!({"runtime":"default","runnerPath":"/usr/bin/podman"}),
                false,
            ),
        ] {
            let payload = NodePayloads::from([(
                NodeId::new("n").unwrap(),
                json!({
                    "nodeType":"container","container":container
                }),
            )]);
            assert_eq!(
                DefaultValidator
                    .validate_with_payloads(definition.clone(), &payload, &context)
                    .is_ok(),
                valid
            );
        }
    }
}
