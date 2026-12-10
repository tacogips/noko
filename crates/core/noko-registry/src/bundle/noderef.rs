//! Cross-workflow node reference resolution.

use std::collections::BTreeSet;

use serde_json::{Map, Value};
use thiserror::Error;

/// Host hooks for checking activation and reading a referenced node.
///
/// Implementations must check activation against the live registry, and load
/// node data from the caller's detached snapshot where applicable.
pub trait SharedNodeSource {
    /// Reject access to disabled or otherwise unavailable workflows.
    fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError>;
    /// Read the referenced node object.
    fn load_node(&self, workflow_id: &str, node_id: &str) -> Result<Value, NodeRefError>;
    /// Read and materialize a node while retaining any source verification guard.
    fn load_materialized_node(
        &self,
        workflow_id: &str,
        node_id: &str,
    ) -> Result<Value, NodeRefError> {
        self.materialize_node(workflow_id, self.load_node(workflow_id, node_id)?)
    }
    /// Materialize assets against the referenced workflow before overlay merging.
    /// Sources without an origin-aware reader reject external assets.
    fn materialize_node(&self, _workflow_id: &str, node: Value) -> Result<Value, NodeRefError> {
        fn contains_asset(value: &Value, parent: &str) -> bool {
            match value {
                Value::Object(map) => map.iter().any(|(key, child)| {
                    !crate::bundle::resolved::is_guest_path(parent, key)
                        && (matches!(
                            key.as_str(),
                            "promptTemplateFile"
                                | "systemPromptTemplateFile"
                                | "sessionStartPromptTemplateFile"
                                | "executable"
                                | "scriptPath"
                                | "workingDirectory"
                                | "containerfilePath"
                                | "contextPath"
                        ) || contains_asset(child, key))
                }),
                Value::Array(items) => items.iter().any(|item| contains_asset(item, parent)),
                _ => false,
            }
        }
        if contains_asset(&node, "") {
            Err(NodeRefError::Source(
                "shared asset origin unavailable".into(),
            ))
        } else {
            Ok(node)
        }
    }
}

/// A reference could not be safely resolved.
#[derive(Debug, PartialEq, Eq, Error)]
pub enum NodeRefError {
    #[error("invalid node reference")]
    InvalidReference,
    #[error("node reference cycle")]
    Cycle,
    #[error("node source error: {0}")]
    Source(String),
}

fn valid_workflow_id(id: &str) -> bool {
    let mut bytes = id.bytes();
    id.len() <= 128
        && bytes.next().is_some_and(|b| b.is_ascii_alphanumeric())
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn valid_node_id(id: &str) -> bool {
    let mut bytes = id.bytes();
    (2..=64).contains(&id.len())
        && bytes
            .next()
            .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

fn merge(base: &mut Map<String, Value>, local: Map<String, Value>) {
    for (key, value) in local {
        match (base.get_mut(&key), value) {
            (Some(Value::Object(existing)), Value::Object(local)) => merge(existing, local),
            (_, value) => {
                base.insert(key, value);
            }
        }
    }
}

/// Resolve a node's `nodeRef` chain and overlay local fields on the target.
pub fn resolve_node(source: &impl SharedNodeSource, node: Value) -> Result<Value, NodeRefError> {
    fn resolve(
        source: &impl SharedNodeSource,
        node: Value,
        seen: &mut BTreeSet<(String, String)>,
    ) -> Result<Value, NodeRefError> {
        let Value::Object(mut local) = node else {
            return Err(NodeRefError::InvalidReference);
        };
        let Some(reference) = local.remove("nodeRef") else {
            return Ok(Value::Object(local));
        };
        let Value::Object(reference) = reference else {
            return Err(NodeRefError::InvalidReference);
        };
        if reference.len() != 2 {
            return Err(NodeRefError::InvalidReference);
        }
        let workflow = reference
            .get("workflowId")
            .and_then(Value::as_str)
            .filter(|id| valid_workflow_id(id))
            .ok_or(NodeRefError::InvalidReference)?;
        let node = reference
            .get("nodeId")
            .and_then(Value::as_str)
            .filter(|id| valid_node_id(id))
            .ok_or(NodeRefError::InvalidReference)?;
        let key = (workflow.to_owned(), node.to_owned());
        if !seen.insert(key.clone()) {
            return Err(NodeRefError::Cycle);
        }
        source.check_activation(workflow)?;
        let target = source.load_materialized_node(workflow, node)?;
        let Value::Object(mut target) = resolve(source, target, seen)? else {
            return Err(NodeRefError::InvalidReference);
        };
        seen.remove(&key);
        merge(&mut target, local);
        Ok(Value::Object(target))
    }
    resolve(source, node, &mut BTreeSet::new())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    struct Source;
    impl SharedNodeSource for Source {
        fn check_activation(&self, workflow: &str) -> Result<(), NodeRefError> {
            if workflow == "disabled" {
                Err(NodeRefError::Source("disabled".into()))
            } else {
                Ok(())
            }
        }
        fn load_node(&self, workflow: &str, _: &str) -> Result<Value, NodeRefError> {
            if workflow == "cycle" {
                Ok(json!({"nodeRef":{"workflowId":"cycle","nodeId":"aa"}}))
            } else {
                Ok(json!({"name":"shared","nested":{"base":1,"override":1}}))
            }
        }
    }

    #[test]
    fn resolves_local_overrides_and_rejects_cycles_and_disabled() {
        let resolved = resolve_node(&Source, json!({"nodeRef":{"workflowId":"shared","nodeId":"aa"},"name":"local","nested":{"override":2}})).unwrap();
        assert_eq!(
            resolved,
            json!({"name":"local","nested":{"base":1,"override":2}})
        );
        assert_eq!(
            resolve_node(
                &Source,
                json!({"nodeRef":{"workflowId":"cycle","nodeId":"aa"}})
            ),
            Err(NodeRefError::Cycle)
        );
        assert!(matches!(
            resolve_node(
                &Source,
                json!({"nodeRef":{"workflowId":"disabled","nodeId":"aa"}})
            ),
            Err(NodeRefError::Source(_))
        ));
        assert_eq!(
            resolve_node(
                &Source,
                json!({"nodeRef":{"workflowId":"shared","nodeId":"A"}})
            ),
            Err(NodeRefError::InvalidReference)
        );
    }
}
