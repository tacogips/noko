//! Validation of supported node payload field types.
use crate::instance::{AgentSandbox, Backend, Effort, sandbox::Sandbox};
use serde_json::Value;

pub(super) fn valid(key: &str, value: &Value) -> Option<bool> {
    Some(match key {
        "id"
        | "description"
        | "prompt"
        | "systemPrompt"
        | "promptTemplate"
        | "systemPromptTemplate"
        | "model"
        | "workingDirectory"
        | "baseURL"
        | "apiKeyEnvironment"
        | "systemPromptTemplateFile"
        | "promptTemplateFile"
        | "sessionStartPromptTemplate"
        | "sessionStartPromptTemplateFile" => value.is_string(),
        "requiredEnvironment" => value
            .as_array()
            .is_some_and(|items| items.iter().all(Value::is_string)),
        "includeRuntimeVariablesInPrompt" => value.is_boolean(),
        "promptMaxBytes" => value.as_i64().is_some(),
        "timeoutMs" => value.as_u64().is_some_and(|n| n > 0),
        "nodeType" => {
            value.is_null()
                || matches!(
                    value.as_str(),
                    Some(
                        "agent"
                            | "command"
                            | "container"
                            | "sleep"
                            | "user-action"
                            | "plugin"
                            | "addon"
                    )
                )
        }
        "executionBackend" => serde_json::from_value::<Backend>(value.clone()).is_ok(),
        "agentSandbox" => serde_json::from_value::<AgentSandbox>(value.clone()).is_ok(),
        "effort" => serde_json::from_value::<Effort>(value.clone()).is_ok(),
        "modelFreeze" => value.is_boolean(),
        "backendPolicy" => {
            serde_json::from_value::<crate::model::BackendPolicy>(value.clone()).is_ok()
        }
        "input" => serde_json::from_value::<crate::model::InputContract>(value.clone()).is_ok(),
        "promptVariants" => serde_json::from_value::<
            std::collections::BTreeMap<String, crate::model::PromptVariant>,
        >(value.clone())
        .is_ok(),
        "command" => crate::model::decode_command(value.clone()).is_ok(),
        // Written by the bundle loader; the digest must match the files.
        crate::guest_bundle::GUEST_BUNDLE_KEY => crate::guest_bundle::GuestBundle::from_payload(
            &serde_json::json!({ crate::guest_bundle::GUEST_BUNDLE_KEY: value }),
        )
        .is_ok(),
        "container" => crate::model::decode_container(value.clone()).is_ok(),
        "sleep" => serde_json::from_value::<crate::model::SleepExecution>(value.clone()).is_ok(),
        "sandbox" => {
            serde_json::from_value::<Sandbox>(value.clone()).is_ok_and(|s| s.validate().is_ok())
        }
        "agentToolPolicy" => {
            serde_json::from_value::<crate::model::AgentToolPolicy>(value.clone()).is_ok()
        }
        "agentEnvironment" => serde_json::from_value::<
            std::collections::BTreeMap<String, crate::model::EnvironmentBinding>,
        >(value.clone())
        .is_ok_and(|bindings| {
            bindings
                .values()
                .all(crate::model::EnvironmentBinding::valid)
        }),
        "variables" | "output" | "sessionPolicy" => value.is_object(),
        "memories" => {
            serde_json::from_value::<Vec<crate::model::MemoryDeclaration>>(value.clone()).is_ok()
        }
        _ => return None,
    })
}
#[cfg(test)]
mod tests {
    use super::valid;
    use serde_json::json;
    #[test]
    fn validates_patch_fields_and_sandbox() {
        assert_eq!(valid("modelFreeze", &json!(true)), Some(true));
        assert_eq!(valid("effort", &json!("xhigh")), Some(true));
        assert_eq!(valid("effort", &json!("maximum")), Some(false));
        assert_eq!(valid("executionBackend", &json!("codex-agent")), Some(true));
        assert_eq!(valid("executionBackend", &json!("bogus")), Some(false));
        assert_eq!(valid("sandbox", &json!({"readPaths":["/"]})), Some(false));
        assert_eq!(valid("sandbox", &json!({"readPaths":["/tmp"]})), Some(true));
        assert_eq!(valid("unknown", &json!(true)), None);
    }
    #[test]
    fn memory_declarations_require_typed_strict_objects() {
        assert_eq!(
            valid("memories", &json!([{"id":"m","scope":"workflow"}])),
            Some(true)
        );
        assert_eq!(valid("memories", &json!([42])), Some(false));
        assert_eq!(
            valid("memories", &json!([{"id":"m","extra":true}])),
            Some(false)
        );
        assert_eq!(
            valid("memories", &json!([{"id":"m","defaultLimit":"wrong"}])),
            Some(false)
        );
    }
    #[test]
    fn command_payload_validation_checks_locks() {
        use crate::model::{NodeId, WorkflowDefinition};
        use crate::plugin::{PluginCatalog, ValidationContext};
        use crate::validate::{DefaultValidator, NodePayloads};
        let source =
            serde_json::from_value(json!({"id":"w", "nodes":[{"id":"n", "kind":"command"}]}))
                .unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let payload = |locks| {
            NodePayloads::from([(
                NodeId::new("n").unwrap(),
                json!({"nodeType":"command", "command":{"executable":"echo", "executionLocks":locks}}),
            )])
        };
        let valid = json!({"directoryEnvironment":"LOCK_DIR", "resources":[{"name":"repo", "mode":"exclusive"}]});
        assert!(
            DefaultValidator
                .validate_with_payloads(definition.clone(), &payload(valid), &context)
                .is_ok()
        );
        let invalid = json!({"directoryEnvironment":"LOCK_DIR", "resources":[{"name":"repo", "mode":"exclusive"},{"name":"repo", "mode":"shared"}]});
        assert!(
            DefaultValidator
                .validate_with_payloads(definition, &payload(invalid), &context)
                .is_err()
        );
    }
}
