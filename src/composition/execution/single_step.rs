//! Restrict a catalog-resolved workflow to one selected step.
use noko_adapter::workflow_plugin::AuthenticatedOwner;
use noko_graphql::execution::{
    CatalogGatherRouteWitness, ExecutionFactory, ExecutionRejection, TrustedWorkflow,
};
use noko_runner::{
    dispatch::driver::DispatchDriver,
    runner::{dispatch::MonitoredDriver, execution::StepExecutionDriver},
};
use noko_session::SessionSnapshot;
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{NodePayloads, ValidatedStep, ValidatedWorkflow},
};
use std::sync::Arc;

pub(super) struct SingleStepFactory {
    pub inner: Arc<dyn ExecutionFactory>,
    pub step_id: String,
    pub config: Option<serde_json::Value>,
}
impl ExecutionFactory for SingleStepFactory {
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
        let mut authored = trusted.definition.authored().clone();
        let mut step = trusted
            .definition
            .steps()
            .iter()
            .find(|s| s.id.as_str() == self.step_id)
            .cloned()
            .ok_or_else(|| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: format!("unknown step: {}", self.step_id),
            })?;
        if let Some(config) = &self.config {
            let node = authored
                .nodes
                .iter_mut()
                .chain(&mut authored.node_registry)
                .find(|node| node.id == step.node_id)
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "selected step node not found".into(),
                })?;
            let mut value = serde_json::to_value(&*node).map_err(|e| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: e.to_string(),
            })?;
            let existing = value
                .as_object_mut()
                .and_then(|object| {
                    object
                        .entry("config")
                        .or_insert_with(|| serde_json::json!({}))
                        .as_object_mut()
                })
                .ok_or_else(|| ExecutionRejection {
                    code: "INVALID_EXECUTION".into(),
                    message: "node config must be an object".into(),
                })?;
            existing.extend(
                config
                    .as_object()
                    .ok_or_else(|| ExecutionRejection {
                        code: "INVALID_EXECUTION".into(),
                        message: "config must be an object".into(),
                    })?
                    .clone(),
            );
            *node = serde_json::from_value(value).map_err(|e| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: e.to_string(),
            })?;
        }
        step.transitions.clear();
        authored.steps = Some(vec![step]);
        authored.transitions.clear();
        authored.attributes.remove("entryStepId");
        authored.attributes.remove("managerStepId");
        authored.loop_metadata = None;
        let mut definition =
            WorkflowDefinition::materialize(authored).map_err(|e| ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: e.to_string(),
            })?;
        if let Some(pin) = trusted.definition.source_pin() {
            definition = definition.with_source_pin(pin.clone());
        }
        trusted.definition = definition;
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
        self.inner.driver(workflow, payloads)
    }
    fn driver_for_owner(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.inner.driver_for_owner(workflow, payloads, owner)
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
