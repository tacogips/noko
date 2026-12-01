//! Closed classification of the Work host's supported continuation state.
use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::model::{HandoverContract, HandoverPacket};

/// Marker written by the claimed Work host for its default-timeout semantics.
pub const DEFAULT_TIMEOUT_MARKER: &str = "_nokoWorkDefaultTimeout";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Classification {
    schema: u32,
    metadata: BTreeMap<String, MetadataProvenance>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct MetadataProvenance {
    source: Source,
    class: MetadataClass,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Source {
    ClaimedWorkHost,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum MetadataClass {
    WorkDefaultTimeout,
}

/// Construct the exact classification for state supported by the Work host.
/// Unknown state fails closed; errors never contain state keys or values.
pub fn classify(variables: &Value, metadata: &Value) -> Result<Value, &'static str> {
    let variables = variables.as_object().ok_or("invalid continuation")?;
    let metadata = metadata.as_object().ok_or("invalid continuation")?;
    if !variables.is_empty() {
        return Err("unsupported continuation");
    }
    let mut classes = BTreeMap::new();
    for (key, value) in metadata {
        if key != DEFAULT_TIMEOUT_MARKER || value != &json!({"version":1,"mode":"none"}) {
            return Err("unsupported continuation");
        }
        classes.insert(
            key.clone(),
            MetadataProvenance {
                source: Source::ClaimedWorkHost,
                class: MetadataClass::WorkDefaultTimeout,
            },
        );
    }
    serde_json::to_value(Classification {
        schema: 1,
        metadata: classes,
    })
    .map_err(|_| "invalid continuation")
}

/// Verify the complete classified state. Legacy packets without a classification
/// remain valid only for empty state.
pub fn verify(contract: &HandoverContract) -> Result<(Value, Value), &'static str> {
    let empty = json!({});
    let variables = contract.properties.get("variables").unwrap_or(&empty);
    let metadata = contract.properties.get("metadata").unwrap_or(&empty);
    let expected = classify(variables, metadata)?;
    match contract.properties.get("continuation") {
        Some(value) if value == &expected => (),
        None if variables == &empty && metadata == &empty => (),
        _ => return Err("invalid continuation"),
    }
    Ok((variables.clone(), metadata.clone()))
}

/// Validate the envelope of a newly staged continuation. Legacy empty
/// continuations can still be read, but new stages have a closed envelope.
pub fn verify_stage_packet(packet: &HandoverPacket) -> Result<(), &'static str> {
    verify(&packet.contract)?;
    if !packet.contract.properties.contains_key("continuation")
        && packet.contract.guard_policy != json!({})
    {
        return Err("invalid continuation");
    }
    if packet.contract.properties.contains_key("continuation") {
        let guard: crate::task::GuardPolicy =
            serde_json::from_value(packet.contract.guard_policy.clone())
                .map_err(|_| "invalid continuation")?;
        if guard.handover.is_some()
            || guard
                .inactivity
                .as_ref()
                .is_some_and(|value| !value.heartbeat_backends.is_empty())
            || serde_json::to_value(&guard).map_err(|_| "invalid continuation")?
                != packet.contract.guard_policy
        {
            return Err("invalid continuation");
        }
    }
    let contract_keys = [
        "resumeStepId",
        "variables",
        "metadata",
        "remainingSteps",
        "continuation",
    ];
    if packet
        .contract
        .properties
        .keys()
        .any(|key| !contract_keys.contains(&key.as_str()))
    {
        return Err("invalid continuation");
    }
    let packet_keys = [
        "id",
        "taskId",
        "intentId",
        "fromAttemptId",
        "fromSessionId",
        "generation",
        "createdAt",
        "reason",
        "workflow",
        "progressNote",
    ];
    if packet
        .properties
        .keys()
        .any(|key| !packet_keys.contains(&key.as_str()))
        || !packet.sinks.is_empty()
    {
        return Err("invalid continuation");
    }
    let reason = packet
        .properties
        .get("reason")
        .ok_or("invalid continuation")?;
    if reason != &json!({"kind":"operatorMove", "message":"Work continuation requested"})
        && reason != &json!({"kind":"operatorMove"})
        && reason != &json!({"kind":"inactivity"})
    {
        let reason_object = reason.as_object().ok_or("invalid continuation")?;
        let kind = reason_object
            .get("kind")
            .and_then(Value::as_str)
            .ok_or("invalid continuation")?;
        let payload_key = match kind {
            "userInputRequired" => "question",
            "userPresenceRequired" => "presence",
            _ => return Err("invalid continuation"),
        };
        if reason_object.len() != 2 {
            return Err("invalid continuation");
        }
        let mut envelope = serde_json::Map::new();
        envelope.insert("reason".into(), json!(kind));
        envelope.insert(
            payload_key.into(),
            reason_object
                .get(payload_key)
                .cloned()
                .ok_or("invalid continuation")?,
        );
        envelope.insert(
            "resumeStepId".into(),
            packet
                .contract
                .properties
                .get("resumeStepId")
                .cloned()
                .ok_or("invalid continuation")?,
        );
        if let Some(note) = packet.properties.get("progressNote") {
            envelope.insert("progressNote".into(), note.clone());
        }
        if !crate::workstore::request::validate_authored_envelope(&Value::Object(envelope)) {
            return Err("invalid continuation");
        }
    } else if packet.properties.contains_key("progressNote") {
        return Err("invalid continuation");
    }
    let workflow = packet
        .properties
        .get("workflow")
        .and_then(Value::as_object)
        .ok_or("invalid continuation")?;
    if workflow.len() != 1 || !workflow.get("workflowId").is_some_and(Value::is_string) {
        return Err("invalid continuation");
    }
    Ok(())
}

/// Check that the continuation is the exact reachable suffix of the admitted graph.
pub fn verify_graph(
    packet: &HandoverPacket,
    graph: &noko_workflow::model::WorkflowGraph,
) -> Result<(), &'static str> {
    let properties = &packet.contract.properties;
    let step = properties
        .get("resumeStepId")
        .and_then(Value::as_str)
        .ok_or("invalid continuation")?;
    let step = noko_workflow::model::StepId::new(step).map_err(|_| "invalid continuation")?;
    let remaining = super::builder::remaining_steps(graph, &step);
    if remaining.is_empty() {
        return Err("invalid continuation");
    }
    match properties.get("remainingSteps") {
        Some(value) if *value == json!(remaining) => Ok(()),
        None if !properties.contains_key("continuation") => Ok(()),
        _ => Err("invalid continuation"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_classification_and_legacy_empty_packets() {
        let mut contract = HandoverContract {
            guard_policy: json!({}),
            properties: serde_json::Map::new(),
        };
        assert_eq!(verify(&contract).unwrap(), (json!({}), json!({})));
        let metadata = json!({"_nokoWorkDefaultTimeout":{"version":1,"mode":"none"}});
        contract.properties.insert("variables".into(), json!({}));
        contract
            .properties
            .insert("metadata".into(), metadata.clone());
        assert!(verify(&contract).is_err());
        contract.properties.insert(
            "continuation".into(),
            classify(&json!({}), &metadata).unwrap(),
        );
        assert_eq!(verify(&contract).unwrap(), (json!({}), metadata));
        contract.properties.get_mut("continuation").unwrap()["schema"] = json!(2);
        assert!(verify(&contract).is_err());
    }

    #[test]
    fn unknown_and_secret_shaped_state_is_rejected() {
        for state in [
            json!({"foo":"synthetic-secret"}),
            json!({"priorReviewFeedback":{"apiToken":"synthetic-secret"}}),
        ] {
            assert!(classify(&state, &json!({})).is_err());
        }
        assert!(classify(&json!({}), &json!({"_nokoReviewOverlayBase":{}})).is_err());
        assert!(classify(&json!({}), &json!({"_nokoRecoveryWitness":{}})).is_err());
    }
}
