//! Apply a selected prompt variant before validation.
use noko_adapter::workflow_plugin::AuthenticatedOwner;
use noko_graphql::execution::{
    CatalogGatherRouteWitness, ExecutionFactory, ExecutionRejection, TrustedWorkflow,
};
use noko_runner::{
    dispatch::driver::DispatchDriver,
    runner::{dispatch::MonitoredDriver, execution::StepExecutionDriver},
};
use noko_session::SessionSnapshot;
use noko_workflow::validate::{NodePayloads, ValidatedStep, ValidatedWorkflow};
use std::sync::Arc;

pub(super) struct VariantFactory {
    pub inner: Arc<dyn ExecutionFactory>,
    pub step_id: Option<String>,
    pub variant: String,
    pub monitored_override: Option<Arc<dyn StepExecutionDriver>>,
}
impl ExecutionFactory for VariantFactory {
    fn artifact_binding(
        &self,
        workflow: &TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        self.inner.artifact_binding(workflow)
    }

    fn complete_session(&self, session: &noko_session::SessionId) {
        self.inner.complete_session(session);
    }
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let mut trusted = self.inner.resolve(name, instance)?;
        let step = if let Some(id) = &self.step_id {
            trusted
                .definition
                .steps()
                .iter()
                .find(|step| step.id.as_str() == id)
        } else {
            super::entry::entry_step(&trusted.definition)
        }
        .ok_or_else(|| invalid("target step not found"))?;
        let node_id = step.node_id.clone();
        let mut applied = false;
        if let Some(payload) = trusted.payloads.get_mut(&node_id)
            && payload.get("promptVariants").is_some()
        {
            apply_variant(payload, &self.variant)?;
            applied = true;
        }
        let mut authored = trusted.definition.authored().clone();
        if let Some(node) = authored
            .nodes
            .iter_mut()
            .chain(&mut authored.node_registry)
            .find(|node| node.id == node_id)
        {
            let mut value = serde_json::to_value(&*node).map_err(|_| invalid("invalid node"))?;
            if value.get("promptVariants").is_some() {
                apply_variant(&mut value, &self.variant)?;
                *node =
                    serde_json::from_value(value).map_err(|_| invalid("invalid prompt variant"))?;
                applied = true;
            } else if let Some(payload) = trusted.payloads.get(&node_id)
                && let Some(prompt) = payload
                    .get("promptTemplate")
                    .or_else(|| payload.get("prompt"))
                    .and_then(|v| v.as_str())
                && let Some(obj) = value.as_object_mut()
            {
                if obj.contains_key("promptTemplate") {
                    obj.insert(
                        "promptTemplate".into(),
                        serde_json::Value::String(prompt.into()),
                    );
                } else if obj.contains_key("prompt") {
                    obj.insert("prompt".into(), serde_json::Value::String(prompt.into()));
                }
                if let Ok(updated) = serde_json::from_value(value) {
                    *node = updated;
                }
            }
            if applied {
                let mut definition =
                    noko_workflow::model::WorkflowDefinition::materialize(authored)
                        .map_err(|_| invalid("invalid workflow"))?;
                if let Some(pin) = trusted.definition.source_pin() {
                    definition = definition.with_source_pin(pin.clone());
                }
                trusted.definition = definition;
            }
        }
        if !applied {
            return Err(invalid("unknown prompt variant"));
        }
        Ok(trusted)
    }
    fn pin_receipt(
        &self,
        operation: &noko_registry::mutable::PinOperation,
    ) -> Result<Option<noko_registry::mutable::PinReceipt>, ExecutionRejection> {
        self.inner.pin_receipt(operation)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let dispatch = self.inner.driver(workflow, payloads)?;
        Ok(match &self.monitored_override {
            Some(driver) => dispatch.with_monitored_driver(driver.clone()),
            None => dispatch,
        })
    }
    fn driver_for_owner(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let dispatch = self.inner.driver_for_owner(workflow, payloads, owner)?;
        Ok(match &self.monitored_override {
            Some(driver) => dispatch.with_monitored_driver(driver.clone()),
            None => dispatch,
        })
    }
    fn selects_registered_driver(
        &self,
        dispatch: &DispatchDriver,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        driver: &Arc<dyn StepExecutionDriver>,
    ) -> bool {
        self.inner
            .selects_registered_driver(dispatch, step, snapshot, driver)
    }
    fn gather_route_witness(&self, dispatch: &DispatchDriver) -> Option<CatalogGatherRouteWitness> {
        self.inner.gather_route_witness(dispatch)
    }
    fn monitored_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        self.inner.monitored_driver(workflow, payloads)
    }
}

fn invalid(message: &str) -> ExecutionRejection {
    ExecutionRejection {
        code: "INVALID_EXECUTION".into(),
        message: message.into(),
    }
}

fn apply_variant(payload: &mut serde_json::Value, variant: &str) -> Result<(), ExecutionRejection> {
    let selected = payload
        .get("promptVariants")
        .and_then(|v| v.get(variant))
        .and_then(|v| v.as_object())
        .cloned()
        .ok_or_else(|| invalid("unknown prompt variant"))?;
    let object = payload
        .as_object_mut()
        .ok_or_else(|| invalid("invalid node payload"))?;
    object.remove("promptVariants");
    object.extend(selected);
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn variant_overlays_selected_prompt() {
        let mut payload = serde_json::json!({"promptTemplate":"original", "promptVariants":{"brief":{"promptTemplate":"brief"}}});
        super::apply_variant(&mut payload, "brief").unwrap();
        assert_eq!(payload["promptTemplate"], "brief");
        assert_eq!(
            super::apply_variant(&mut payload, "missing")
                .unwrap_err()
                .code,
            "INVALID_EXECUTION"
        );
    }
}
