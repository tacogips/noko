use noko_runner::dispatch::{AttemptExecutionContext, LegacyTeardownPolicy, MonitoredNodeAdapter};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, NodePayload,
    outputschema::{ValidationStatus, ValidatorOptions, validate_output},
};
use serde_json::Value;
use std::sync::Arc;

pub(super) struct TypedAgent {
    pub inner: Arc<dyn MonitoredNodeAdapter>,
    pub schema: Value,
}

fn validate_result(outcome: NodeOutcome, schema: &Value) -> Result<NodeOutcome, AdapterError> {
    let text = outcome
        .output
        .get("text")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError("agent output is not JSON text".into()))?;
    let value: Value = serde_json::from_str(text)
        .map_err(|_| AdapterError("agent output is not valid JSON".into()))?;
    // A routing envelope carries the contract in its payload; publication
    // checks the flags and routes on them.
    let contract = match value.get("when") {
        Some(Value::Object(_)) => value.get("payload").unwrap_or(&value),
        _ => &value,
    };
    if validate_output(schema, contract, true, &ValidatorOptions::default()).ok()
        != Some(ValidationStatus::Accepted)
    {
        return Err(AdapterError(
            "agent output failed its declared schema".into(),
        ));
    }
    Ok(NodeOutcome { output: value })
}

impl MonitoredNodeAdapter for TypedAgent {
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        self.inner.teardown_policy()
    }

    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.inner.end_session_run(session);
    }

    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            validate_result(
                self.inner.execute_monitored(payload, ctx).await?,
                &self.schema,
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn validates_typed_result_and_rejects_invalid_or_mismatched_output() {
        let schema = json!({"type":"object", "properties":{"approved":{"type":"boolean"}}, "required":["approved"]});
        let outcome = |text| NodeOutcome {
            output: json!({"text":text}),
        };
        assert_eq!(
            validate_result(outcome("{\"approved\":true}"), &schema)
                .unwrap()
                .output,
            json!({"approved":true})
        );
        let routed = "{\"when\":{\"pass\":true},\"payload\":{\"approved\":true}}";
        assert_eq!(
            validate_result(outcome(routed), &schema).unwrap().output["when"]["pass"],
            true
        );
        let invalid = "{\"when\":{\"pass\":true},\"payload\":{}}";
        assert!(validate_result(outcome(invalid), &schema).is_err());
        assert!(validate_result(outcome("not json"), &schema).is_err());
        assert!(validate_result(outcome("{\"approved\":\"yes\"}"), &schema).is_err());
    }
}
