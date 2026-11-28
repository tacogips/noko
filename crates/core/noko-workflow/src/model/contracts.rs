//! Node prompt, input and output projection contracts.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PromptVariant {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_prompt_template: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_prompt_template_file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_template: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_template_file: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_start_prompt_template: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_start_prompt_template_file: Option<String>,
}
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InputContract {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(
        default,
        rename = "jsonSchema",
        skip_serializing_if = "Option::is_none"
    )]
    pub json_schema: Option<Map<String, Value>>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum OutputProjectionKind {
    LatestInputPayload,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OutputProjection {
    pub kind: OutputProjectionKind,
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn typed_contracts_reject_unknown_projection() {
        assert!(
            serde_json::from_value::<OutputProjection>(json!({"kind":"latest-input-payload"}))
                .is_ok()
        );
        assert!(serde_json::from_value::<OutputProjection>(json!({"kind":"other"})).is_err());
        assert!(serde_json::from_value::<InputContract>(json!({"jsonSchema":3})).is_err());
        assert!(serde_json::from_value::<PromptVariant>(json!({"promptTemplateFile":5})).is_err());
    }
}
