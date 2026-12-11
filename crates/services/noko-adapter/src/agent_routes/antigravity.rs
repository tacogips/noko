//! The `antigravity-agent` workflow adapter contract.

use noko_ai_agents::{
    core::{Effort, SessionConfig, Vendor},
    env::resolve_vendor_executable,
    executor::{DefaultReadinessChecker, ReadinessChecker, ReadinessParams, ReadinessStatus},
};
use noko_session::AdapterError;
use noko_workflow::model::{AgentToolPolicy, ToolPreset};
use serde_json::{Map, Value};

/// Node variable that overrides the `agy` executable.
const EXECUTABLE_VARIABLE: &str = "antigravityExecutable";
/// Node variable that appends arguments after the policy arguments.
const ARGUMENTS_VARIABLE: &str = "antigravityAdditionalArgs";

/// The parts of a session configuration that Antigravity builds differently.
#[derive(Debug)]
pub(super) struct Options {
    pub executable: Option<String>,
    pub arguments: Vec<String>,
}

/// Build the executable override and ordered arguments from the authored
/// payload. Step input never reaches either.
pub(super) fn options(
    payload: &Map<String, Value>,
    effort: Option<Effort>,
    sandbox_arguments: Vec<String>,
) -> Result<Options, AdapterError> {
    let variables = payload.get("variables").and_then(Value::as_object);
    let variable = |name: &str| variables.and_then(|variables| variables.get(name));
    let executable = match variable(EXECUTABLE_VARIABLE) {
        None => None,
        Some(Value::String(value)) => Some(value.clone()).filter(|value| !value.is_empty()),
        Some(_) => {
            return Err(AdapterError(format!(
                "antigravity-agent variables.{EXECUTABLE_VARIABLE} must be a string"
            )));
        }
    };
    let mut authored = policy_arguments(payload.get("agentToolPolicy"))?;
    if let Some(value) = variable(ARGUMENTS_VARIABLE) {
        let invalid = || {
            AdapterError(format!(
                "antigravity-agent variables.{ARGUMENTS_VARIABLE} must be an array of strings"
            ))
        };
        for item in value.as_array().ok_or_else(invalid)? {
            authored.push(item.as_str().ok_or_else(invalid)?.to_owned());
        }
    }
    if authored.iter().any(|argument| argument.contains("{{")) {
        return Err(AdapterError(
            "antigravity-agent arguments are not templated and must not contain \"{{\"".into(),
        ));
    }
    let mut arguments = vec!["--disable-slash-commands".to_owned()];
    if let Some(effort) = effort {
        arguments.extend(["--effort".to_owned(), effort.as_str().to_owned()]);
    }
    arguments.extend(sandbox_arguments);
    arguments.extend(authored);
    Ok(Options {
        executable,
        arguments,
    })
}

/// The shared and Antigravity argument lists of an authored tool policy.
fn policy_arguments(value: Option<&Value>) -> Result<Vec<String>, AdapterError> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let policy: AgentToolPolicy = serde_json::from_value(value.clone())
        .map_err(|_| AdapterError("invalid agentToolPolicy".into()))?;
    if let Some(preset) = &policy.preset {
        let name = match preset {
            ToolPreset::None => "none",
            ToolPreset::WebSearch => "web-search",
            ToolPreset::ShellReadonly => "shell-readonly",
        };
        return Err(AdapterError(format!(
            "antigravity-agent cannot enforce the agentToolPolicy preset restriction \"{name}\"; \
             remove the preset or use another backend"
        )));
    }
    if !policy.codex_arguments.is_empty()
        || !policy.claude_arguments.is_empty()
        || !policy.cursor_arguments.is_empty()
    {
        return Err(AdapterError("unsupported agentToolPolicy arguments".into()));
    }
    let mut arguments = policy.additional_arguments;
    arguments.extend(policy.antigravity_arguments);
    Ok(arguments)
}

/// Fail a dispatch clearly when the executable cannot be found.
pub(super) fn ensure_ready(config: &SessionConfig) -> Result<(), AdapterError> {
    let executable = resolve_vendor_executable(
        Vendor::Antigravity,
        config.executable.as_deref(),
        &config.env,
    )
    .map_err(|error| AdapterError(format!("antigravity-agent executable: {error}")))?;
    // A relative path resolves against the child's working directory.
    let candidate = match &config.working_dir {
        Some(working_dir) if executable.contains('/') => {
            working_dir.join(&executable).to_string_lossy().into_owned()
        }
        _ => executable.clone(),
    };
    let status = DefaultReadinessChecker.readiness(&ReadinessParams {
        vendor: Vendor::Antigravity,
        protocol_version: config.protocol_version.clone(),
        executable: Some(candidate),
        api_key_env: None,
        env: config.env.clone(),
    });
    match status {
        ReadinessStatus::Ready => Ok(()),
        ReadinessStatus::Unavailable(_) => Err(AdapterError(format!(
            "antigravity-agent executable is not available: {executable}"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn build(payload: Value) -> Result<Options, AdapterError> {
        options(
            payload.as_object().unwrap(),
            Some(Effort::High),
            vec!["--sandbox".into()],
        )
    }

    #[test]
    fn arguments_follow_the_contract_order() {
        let built = build(json!({
            "agentToolPolicy":{"mode":"backend-arguments", "additionalArguments":["--shared"], "antigravityArguments":["--own"]},
            "variables":{"antigravityAdditionalArgs":["--variable"], "antigravityExecutable":""}
        }))
        .unwrap();
        assert_eq!(built.executable, None);
        assert_eq!(
            built.arguments,
            [
                "--disable-slash-commands",
                "--effort",
                "high",
                "--sandbox",
                "--shared",
                "--own",
                "--variable"
            ]
        );
    }

    #[test]
    fn invalid_variables_and_arguments_are_named() {
        for (payload, expected) in [
            (
                json!({"variables":{"antigravityExecutable":1}}),
                "antigravityExecutable must be a string",
            ),
            (
                json!({"variables":{"antigravityExecutable":null}}),
                "antigravityExecutable must be a string",
            ),
            (
                json!({"variables":{"antigravityAdditionalArgs":"--a"}}),
                "antigravityAdditionalArgs must be an array of strings",
            ),
            (
                json!({"variables":{"antigravityAdditionalArgs":["--a", 1]}}),
                "antigravityAdditionalArgs must be an array of strings",
            ),
            (
                json!({"variables":{"antigravityAdditionalArgs":["{{secret}}"]}}),
                "must not contain",
            ),
            (
                json!({"agentToolPolicy":{"antigravityArguments":["--x={{a}}"]}}),
                "must not contain",
            ),
            (
                json!({"agentToolPolicy":{"codexArguments":["--a"]}}),
                "unsupported agentToolPolicy arguments",
            ),
            (
                json!({"agentToolPolicy":{"claudeArguments":["--a"]}}),
                "unsupported agentToolPolicy arguments",
            ),
            (
                json!({"agentToolPolicy":{"cursorArguments":["--a"]}}),
                "unsupported agentToolPolicy arguments",
            ),
            (
                json!({"agentToolPolicy":{"preset":"none"}}),
                "antigravity-agent cannot enforce the agentToolPolicy preset restriction \"none\"",
            ),
        ] {
            let error = build(payload.clone()).unwrap_err().0;
            assert!(error.contains(expected), "{payload}: {error}");
        }
    }

    #[test]
    fn readiness_resolves_relative_paths_and_names_missing_commands() {
        let directory = tempfile::tempdir().unwrap();
        let config = |executable: &str| SessionConfig {
            vendor: Vendor::Antigravity,
            protocol_version: "1.0".into(),
            model: None,
            system_prompt: None,
            working_dir: Some(directory.path().to_path_buf()),
            executable: Some(executable.into()),
            arguments: vec![],
            env: Default::default(),
            extra_env: Default::default(),
            base_url: None,
            provider_name: None,
            api_key_env: None,
            effort: None,
            web_search: false,
            tool_policy_preset: None,
            permissions: noko_ai_agents::core::PermissionMode::Ask,
            mcp_servers: vec![],
            vendor_session_id: None,
            session_reuse: false,
            retry: noko_ai_agents::core::RetryPolicy {
                max_attempts: 1,
                initial_delay_ms: 0,
                max_delay_ms: 0,
            },
            cursor_api: None,
            codex_auth_coordination: Default::default(),
        };
        assert_eq!(
            ensure_ready(&config("./missing-agy")).unwrap_err().0,
            "antigravity-agent executable is not available: ./missing-agy"
        );
        assert_eq!(
            ensure_ready(&config("agy")).unwrap_err().0,
            "antigravity-agent executable is not available: agy"
        );
        assert!(ensure_ready(&config("/nonexistent/agy")).is_err());
    }
}
