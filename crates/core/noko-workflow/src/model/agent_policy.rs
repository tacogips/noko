//! Typed agent tool policy and environment bindings.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ToolMode {
    BackendDefault,
    BackendArguments,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ToolPreset {
    None,
    WebSearch,
    ShellReadonly,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AgentToolPolicy {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<ToolPreset>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<ToolMode>,
    #[serde(default)]
    pub additional_arguments: Vec<String>,
    #[serde(default)]
    pub codex_arguments: Vec<String>,
    #[serde(default)]
    pub claude_arguments: Vec<String>,
    #[serde(default)]
    pub cursor_arguments: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub antigravity_arguments: Vec<String>,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EnvironmentBinding {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_env: Option<String>,
    #[serde(default)]
    pub required: bool,
}
impl EnvironmentBinding {
    /// Check binding structure without consulting the ambient process environment.
    pub fn valid(&self) -> bool {
        if self.value.is_some() == self.from_env.is_some()
            || (self.value.is_some() && self.required)
        {
            return false;
        }
        self.from_env.as_ref().is_none_or(|n| {
            n.bytes()
                .next()
                .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
                && n.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        })
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn binding_and_policy_are_checked() {
        let b: EnvironmentBinding =
            serde_json::from_value(json!({"fromEnv":"TOKEN", "required":true})).unwrap();
        assert!(b.valid());
        let b: EnvironmentBinding =
            serde_json::from_value(json!({"value":"x", "required":true})).unwrap();
        assert!(!b.valid());
        let b: EnvironmentBinding = serde_json::from_value(json!({"fromEnv":"BAD-NAME"})).unwrap();
        assert!(!b.valid());
        assert!(
            serde_json::from_value::<AgentToolPolicy>(
                json!({"preset":"web-search", "mode":"backend-arguments"})
            )
            .is_ok()
        );
        assert!(serde_json::from_value::<AgentToolPolicy>(json!({"preset":"unknown"})).is_err());
    }
    #[test]
    fn antigravity_arguments_round_trip_and_are_omitted_when_empty() {
        let policy: AgentToolPolicy =
            serde_json::from_value(json!({"antigravityArguments":["--flag", "value"]})).unwrap();
        assert_eq!(policy.antigravity_arguments, ["--flag", "value"]);
        assert_eq!(
            serde_json::to_value(&policy).unwrap()["antigravityArguments"],
            json!(["--flag", "value"])
        );
        for value in [json!({}), json!({"antigravityArguments":[]})] {
            let empty: AgentToolPolicy = serde_json::from_value(value).unwrap();
            assert!(
                serde_json::to_value(empty)
                    .unwrap()
                    .get("antigravityArguments")
                    .is_none()
            );
        }
    }
}
