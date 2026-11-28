//! Cycle-free handover declaration contracts.

use serde::{Deserialize, Serialize};

/// Supported handover sink kinds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HandoverSinkKind {
    Store,
    GitRef,
    File,
    Command,
}

/// Configuration of one handover destination.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HandoverSink {
    pub kind: HandoverSinkKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
}

/// Handover destinations declared by a workflow.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HandoverDeclaration {
    pub sinks: Vec<HandoverSink>,
}

/// Output fields identifying deliverables in a store.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DeliverableProjection {
    pub store: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instance_field: Option<String>,
    pub id_fields: Vec<String>,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn handover_sinks_round_trip_and_forbidden_kind_fails() {
        let input =
            serde_json::json!({"sinks":[{"kind":"store"},{"kind":"gitRef","remote":"origin"}]});
        let declaration: HandoverDeclaration = serde_json::from_value(input.clone()).unwrap();
        assert_eq!(serde_json::to_value(declaration).unwrap(), input);
        assert!(
            serde_json::from_value::<HandoverDeclaration>(
                serde_json::json!({"sinks":[{"kind":"kaiba"}]})
            )
            .is_err()
        );
    }
}
