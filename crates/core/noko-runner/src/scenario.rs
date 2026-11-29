//! Scripted node responses for runner scenarios.

use std::collections::BTreeMap;

use serde_json::Value;

/// Behavior when a scenario does not provide a response for a node attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScenarioMode {
    /// Treat a missing scripted response as an error.
    Strict,
    /// Permit the caller to run its normal backend.
    Fallback,
}

/// One scripted backend response and an optional usage event payload.
#[derive(Debug, Clone, PartialEq)]
pub struct ScenarioResponse {
    pub outcome: Result<Value, String>,
    pub usage: Option<Value>,
}

/// Selection from the scenario, or permission to use the normal backend.
#[derive(Debug, Clone, PartialEq)]
pub enum ScenarioSelection {
    Response(ScenarioResponse),
    Fallback,
}

/// A required scripted response was not present.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("scenario has no response for node {node_id} at index {index}")]
pub struct ScenarioError {
    pub node_id: String,
    pub index: usize,
}

/// One-based response index for an execution and attempt, using saturating arithmetic.
#[must_use]
pub fn scenario_index(consumed: usize, execution_index: usize, attempt: usize) -> usize {
    consumed.saturating_add(1).max(
        execution_index
            .saturating_add(attempt)
            .saturating_sub(1)
            .max(1),
    )
}

/// Stateful selector for per-node scenario responses.
#[derive(Debug, Clone)]
pub struct ScenarioAdapter {
    mode: ScenarioMode,
    responses: BTreeMap<String, Vec<ScenarioResponse>>,
    consumed: BTreeMap<String, usize>,
}

impl ScenarioAdapter {
    /// Creates a selector from per-node response arrays.
    #[must_use]
    pub fn new(mode: ScenarioMode, responses: BTreeMap<String, Vec<ScenarioResponse>>) -> Self {
        Self {
            mode,
            responses,
            consumed: BTreeMap::new(),
        }
    }

    /// Selects and consumes a scripted response; missing responses are not consumed.
    pub fn select(
        &mut self,
        node_id: &str,
        execution_index: usize,
        attempt: usize,
    ) -> Result<ScenarioSelection, ScenarioError> {
        let consumed = self.consumed.get(node_id).copied().unwrap_or(0);
        let index = scenario_index(consumed, execution_index, attempt);
        if let Some(response) = self
            .responses
            .get(node_id)
            .and_then(|items| items.get(index - 1))
        {
            self.consumed.insert(node_id.to_owned(), index);
            return Ok(ScenarioSelection::Response(response.clone()));
        }
        match self.mode {
            ScenarioMode::Strict => Err(ScenarioError {
                node_id: node_id.to_owned(),
                index,
            }),
            ScenarioMode::Fallback => Ok(ScenarioSelection::Fallback),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn index_obeys_consumption_and_execution_attempt() {
        assert_eq!(scenario_index(0, 0, 0), 1);
        assert_eq!(scenario_index(1, 1, 1), 2);
        assert_eq!(scenario_index(0, 3, 2), 4);
        assert_eq!(scenario_index(usize::MAX, 0, 0), usize::MAX);
    }

    #[test]
    fn scripts_consume_per_node_and_support_errors_and_fallback() {
        let responses = BTreeMap::from([(
            "node".to_owned(),
            vec![
                ScenarioResponse {
                    outcome: Ok(json!({"ok": true})),
                    usage: Some(json!({"tokens": 3})),
                },
                ScenarioResponse {
                    outcome: Err("provider failed".into()),
                    usage: None,
                },
            ],
        )]);
        let mut adapter = ScenarioAdapter::new(ScenarioMode::Strict, responses.clone());
        assert!(matches!(
            adapter.select("node", 1, 1),
            Ok(ScenarioSelection::Response(ScenarioResponse {
                outcome: Ok(_),
                usage: Some(_)
            }))
        ));
        assert!(matches!(
            adapter.select("node", 1, 1),
            Ok(ScenarioSelection::Response(ScenarioResponse {
                outcome: Err(_),
                ..
            }))
        ));
        assert!(adapter.select("node", 1, 1).is_err());
        let mut adapter = ScenarioAdapter::new(ScenarioMode::Fallback, responses);
        assert_eq!(
            adapter.select("unknown", 1, 1),
            Ok(ScenarioSelection::Fallback)
        );
    }
}
