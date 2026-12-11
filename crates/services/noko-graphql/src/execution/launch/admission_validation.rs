//! Workflow admission source validation.
use super::*;

pub(super) fn source_pin_json(pin: &noko_workflow::model::WorkflowSourcePin) -> serde_json::Value {
    json!({"originId": pin.origin_id, "mutableRegistryDigest": pin.mutable_registry_digest, "definitionRevision": pin.definition_revision})
}

pub(super) fn admission_without_source(admission: &serde_json::Value) -> Option<serde_json::Value> {
    let mut result = admission.clone();
    let object = result.as_object_mut()?;
    object.remove("launchOverrides");
    object.remove("launchOverridesSha256");
    object.remove("instanceBinding");
    object.remove("artifactBinding");
    object.remove("monitorPolicy");
    object.remove("monitorWorkflow");
    if result.get("version")?.as_u64()? == 3 {
        let source = result.get("workflowSource")?.as_object()?;
        if source.len() != 3
            || ["originId", "mutableRegistryDigest", "definitionRevision"]
                .iter()
                .any(|key| {
                    source
                        .get(*key)
                        .and_then(|v| v.as_str())
                        .is_none_or(str::is_empty)
                })
        {
            return None;
        }
        let object = result.as_object_mut()?;
        object.remove("workflowSource");
        object.insert("version".into(), json!(2));
    }
    Some(result)
}

pub(super) fn validate_source_admission(
    admission: Option<&serde_json::Value>,
    trusted: &TrustedWorkflow,
) -> Result<(), ExecutionRejection> {
    if admission
        .and_then(|v| v.get("version"))
        .and_then(|v| v.as_u64())
        == Some(3)
    {
        let pin = trusted.definition.source_pin().ok_or_else(unavailable)?;
        if admission.and_then(|v| v.get("workflowSource")) != Some(&source_pin_json(pin)) {
            return Err(unavailable());
        }
    }
    Ok(())
}
