//! Riela's `argsTemplate` and `envTemplate` rendering for container nodes.

use std::collections::HashMap;

use noko_procrun::CommandSpec;
use noko_runner::dispatch::agent::STEP_INPUT_KEY;
use noko_session::{AdapterError, NodePayload};
use serde_json::{Map, Value};

use crate::agent_routes::prompt::render;

const MAX_ARGUMENT: usize = 32 * 1024;
const MAX_ARGUMENTS: usize = 128 * 1024;

/// Replace placeholders in the arguments and environment values. Each value
/// stays one argument or one variable; nothing is parsed by a shell.
pub(super) fn apply(
    payload: &NodePayload,
    spec: &mut CommandSpec,
    environment: &mut HashMap<String, String>,
) -> Result<(), AdapterError> {
    let input = payload
        .input
        .get(STEP_INPUT_KEY)
        .ok_or_else(|| AdapterError("container templates need the step input".into()))?;
    let variables = variables(input);
    for argument in &mut spec.args {
        *argument = render(argument, &variables)?;
    }
    if spec
        .args
        .iter()
        .any(|argument| argument.len() > MAX_ARGUMENT || argument.contains('\0'))
        || spec.args.iter().map(String::len).sum::<usize>() > MAX_ARGUMENTS
    {
        return Err(AdapterError(
            "rendered container arguments exceed limits".into(),
        ));
    }
    for value in environment.values_mut() {
        *value = render(value, &variables)?;
        // The environment file is line based.
        if value.contains(['\r', '\n', '\0']) {
            return Err(AdapterError(
                "rendered container environment values must be single lines".into(),
            ));
        }
    }
    Ok(())
}

/// Riela's template variables: the session variables, again as `workflowInput`,
/// and the step's resolved input both as `input` and merged on top.
fn variables(input: &Value) -> Map<String, Value> {
    let object = |key: &str| {
        input
            .get(key)
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default()
    };
    let mut variables = object("requestVariables");
    let resolved = object("resolvedInput");
    let workflow = Value::Object(variables.clone());
    variables.insert("workflowInput".into(), workflow);
    variables.insert("input".into(), Value::Object(resolved.clone()));
    variables.extend(resolved);
    variables
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn policy() -> noko_session::ToolPolicy {
        noko_session::ToolPolicy {
            preset: noko_session::ToolPolicyPreset::Default,
        }
    }

    fn payload(name: &str) -> NodePayload {
        NodePayload {
            input: json!({ STEP_INPUT_KEY: {
                "requestVariables": {"name": name, "index": 3},
                "resolvedInput": {"upstream": "yes"},
            }}),
            tool_policy: policy(),
        }
    }

    #[test]
    fn riela_variables_render_into_single_arguments_and_values() {
        let mut spec = CommandSpec::new("node");
        spec.args = vec![
            "{{workflowInput.name}}".into(),
            "{{ input.upstream }}-{{upstream}}-{{missing}}".into(),
        ];
        let mut environment =
            HashMap::from([("INDEX".to_owned(), "{{workflowInput.index}}".to_owned())]);
        apply(&payload("Ada; rm -rf /"), &mut spec, &mut environment).unwrap();
        assert_eq!(spec.args, ["Ada; rm -rf /", "yes-yes-"]);
        assert_eq!(environment["INDEX"], "3");
    }

    #[test]
    fn values_that_cannot_be_passed_safely_fail() {
        let template = || HashMap::from([("NAME".to_owned(), "{{workflowInput.name}}".to_owned())]);
        let mut spec = CommandSpec::new("node");
        let error = apply(&payload("a\nB=1"), &mut spec, &mut template()).unwrap_err();
        assert!(error.to_string().contains("single lines"), "{error}");
        let missing = NodePayload {
            input: json!({}),
            tool_policy: policy(),
        };
        assert!(apply(&missing, &mut spec, &mut template()).is_err());
    }
}
