//! Checked and replayable publication for a sequential local workflow.

use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

use noko_session::{
    ExecutionStatus, FailureKind, SessionSnapshot, StepExecution,
    outputschema::{ValidationStatus, ValidatorOptions, validate_output},
    resolve_inbox,
};
use noko_workflow::{
    expr::evaluate_expression,
    model::{NodeKind, StepId, Transition, TransitionLabel, TransitionTarget},
    validate::{NodePayloads, ValidatedStep, ValidatedWorkflow, validate_output_schema},
};
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::dispatch::driver::DispatchDriver;

use super::{
    dispatch::MonitoredOutput,
    execution::{
        FanoutPublication, PublishedStepRoute, StagedStepOutput, StepFailure, StepPublication,
    },
};

const RECEIPT_VERSION: u8 = 1;
const MAX_DYNAMIC_SCHEMA_BYTES: usize = 1_000_000;

/// Output or graph outside the supported sequential local publication contract.
#[derive(Debug, thiserror::Error)]
pub enum LocalRouteError {
    #[error("workflow needs a nonlocal publication driver")]
    NonlocalTransition,
    #[error("cross-workflow transition from step {step} needs both toStepId and resumeStepId")]
    UnsupportedCrossWorkflow { step: String },
    #[error("fanout route is unsupported by local publication: {reason}{detail}")]
    UnsupportedFanout {
        step: String,
        reason: &'static str,
        /// Names the node and the missing read-only proof, when that is the cause.
        detail: String,
    },
    #[error("local publication workflow binding is invalid")]
    InvalidWorkflow,
    #[error("output contract is unsupported by local publication")]
    UnsupportedOutput,
}

impl DispatchDriver {
    /// Bind publication to this driver's exact validated graph and host-resolved node payloads.
    /// Monitored nodes must implement the publication-aware execution seam.
    pub fn with_local_routes(mut self, payloads: &NodePayloads) -> Result<Self, LocalRouteError> {
        self.output = Arc::new(LocalRoutePublisher::new(
            Arc::clone(&self.workflow),
            payloads,
        )?);
        Ok(self)
    }
}

/// A publisher built from preflight data, with no external side effects to repeat on recovery.
pub struct LocalRoutePublisher {
    workflow: Arc<ValidatedWorkflow>,
    contracts: BTreeMap<StepId, OutputContract>,
    /// Standard I/O steps without a review gate: they may publish nothing.
    silent_steps: BTreeSet<StepId>,
    plan: [u8; 32],
}

#[derive(Serialize)]
struct OutputContract {
    schema: Option<Value>,
    from: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LocalRouteReceipt {
    version: u8,
    plan: [u8; 32],
    source: StepId,
    selected: Option<usize>,
    output: [u8; 32],
    /// Riela `routingDiagnostics` for flags this publication replaced.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    routing_diagnostics: Vec<String>,
}

impl LocalRoutePublisher {
    /// Bind directly when composing a monitored driver without a dispatch wrapper.
    pub fn new(
        workflow: Arc<ValidatedWorkflow>,
        payloads: &NodePayloads,
    ) -> Result<Self, LocalRouteError> {
        for transition in workflow.definition.transitions() {
            match &transition.target {
                TransitionTarget::Local { .. } | TransitionTarget::Fanout { .. } => {}
                TransitionTarget::CrossWorkflow {
                    entry_step_id: Some(_),
                    resume_step_id: Some(_),
                    ..
                } => {}
                TransitionTarget::CrossWorkflow { .. } => {
                    return Err(LocalRouteError::UnsupportedCrossWorkflow {
                        step: transition.from_step_id.to_string(),
                    });
                }
                TransitionTarget::DynamicWorkflow { .. } => {
                    return Err(LocalRouteError::NonlocalTransition);
                }
            }
        }
        for transition in workflow.definition.transitions() {
            if let TransitionTarget::Fanout {
                fanout_decl,
                external_workflow_id,
                target_step_id,
                join_step_id,
                ..
            } = &transition.target
            {
                // An external callee is proven at its own admission.
                let proof = if external_workflow_id.is_some() {
                    Ok(())
                } else {
                    super::fanout_support::read_only_chain(
                        &workflow,
                        payloads,
                        target_step_id,
                        Some(join_step_id),
                    )
                };
                if let Some(reason) =
                    super::fanout_support::unsupported_local_fanout(fanout_decl, proof.is_ok())
                {
                    return Err(LocalRouteError::UnsupportedFanout {
                        step: transition.from_step_id.to_string(),
                        reason,
                        detail: super::fanout_support::read_only_detail(reason, &proof),
                    });
                }
            }
        }
        let source = workflow.definition.authored();
        let mut contracts = BTreeMap::new();
        let mut silent_steps = BTreeSet::new();
        for step in &workflow.steps {
            let node = source
                .nodes
                .iter()
                .find(|node| node.id == step.step.node_id)
                .or_else(|| {
                    source
                        .node_registry
                        .iter()
                        .find(|node| node.id == step.step.node_id)
                })
                .ok_or(LocalRouteError::InvalidWorkflow)?;
            let contract = OutputContract::new(&node.kind, payloads.get(&node.id))?;
            contracts.insert(step.step.id.clone(), contract);
            let gated = source
                .loop_metadata
                .iter()
                .flat_map(|metadata| &metadata.gates)
                .any(|gate| gate.step_id == step.step.id.as_str());
            if !gated && crate::dispatch::stdio::is_stdio_node(&node.kind, payloads.get(&node.id)) {
                silent_steps.insert(step.step.id.clone());
            }
        }
        let plan =
            value_digest(&(source, &contracts)).map_err(|_| LocalRouteError::InvalidWorkflow)?;
        Ok(Self {
            workflow,
            contracts,
            silent_steps,
            plan,
        })
    }

    fn outgoing<'a>(&'a self, step: &'a StepId) -> impl Iterator<Item = &'a Transition> + 'a {
        self.workflow
            .definition
            .transitions()
            .iter()
            .filter(move |transition| &transition.from_step_id == step)
    }

    /// Complete a step that published nothing: no schema check and no route.
    fn stage_without_output(&self, step: &ValidatedStep) -> Result<StagedStepOutput, String> {
        let payload = Value::Object(Map::new());
        let receipt = LocalRouteReceipt {
            version: RECEIPT_VERSION,
            plan: self.plan,
            source: step.step.id.clone(),
            selected: None,
            output: value_digest(&payload)
                .map_err(|_| "local publication output could not be bound")?,
            routing_diagnostics: Vec::new(),
        };
        Ok(StagedStepOutput {
            accepted_output: payload,
            pending_route_publication: serde_json::to_value(receipt)
                .map_err(|_| "local route receipt could not be staged")?,
        })
    }

    fn checked_stage(
        &self,
        step: &ValidatedStep,
        snapshot: Option<&SessionSnapshot>,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        if !self.workflow.steps.contains(step)
            || snapshot.is_some_and(|snapshot| {
                snapshot.workflow_id != self.workflow.definition.authored().id
            })
        {
            return Err("local publication does not match the validated workflow".into());
        }
        // The marker is in-band, so only an ungated standard I/O step may use it.
        if output.get(crate::dispatch::stdio::NO_OUTPUT_KEY).is_some() {
            if crate::dispatch::stdio::is_no_output(&output)
                && self.silent_steps.contains(&step.step.id)
            {
                return self.stage_without_output(step);
            }
            return Err("this step may not complete without output".into());
        }
        let (mut payload, mut when, completed) = normalize(output)?;
        let contract = self
            .contracts
            .get(&step.step.id)
            .ok_or("local publication output contract is missing")?;
        contract.validate(step, snapshot, &payload, completed)?;
        let metadata = snapshot.map(|snapshot| &snapshot.metadata);
        if let Some(metadata) = metadata {
            crate::loop_guard::carry_outcome(metadata, &mut payload);
        }
        let routing_diagnostic = crate::loop_guard::reconcile_routing(
            &self.workflow,
            &step.step.id,
            metadata,
            &mut when,
            &payload,
        );

        let mut selected = None;
        let mut predicates = None;
        for (index, transition) in self.outgoing(&step.step.id).enumerate() {
            let (condition, label) = match &transition.target {
                TransitionTarget::Local {
                    condition, label, ..
                }
                | TransitionTarget::CrossWorkflow {
                    condition, label, ..
                }
                | TransitionTarget::Fanout {
                    condition, label, ..
                } => (condition, label),
                _ => return Err("local publication encountered a nonlocal transition".into()),
            };
            if !matches_label(label.as_ref(), &when, &payload) {
                continue;
            }
            if let Some(condition) = condition {
                let scope = predicates.get_or_insert_with(|| {
                    let mut scope = payload.as_object().cloned().unwrap_or_default();
                    scope.insert("payload".into(), payload.clone());
                    scope.insert("when".into(), Value::Object(when.clone()));
                    Value::Object(scope)
                });
                if !evaluate_expression(condition, scope)
                    .map_err(|_| "local route condition could not be evaluated")?
                {
                    continue;
                }
            }
            if selected.replace(index).is_some() {
                return Err("multiple local routes matched a sequential step".into());
            }
        }
        let receipt = LocalRouteReceipt {
            version: RECEIPT_VERSION,
            plan: self.plan,
            source: step.step.id.clone(),
            selected,
            output: value_digest(&payload)
                .map_err(|_| "local publication output could not be bound")?,
            routing_diagnostics: routing_diagnostic.into_iter().collect(),
        };
        Ok(StagedStepOutput {
            accepted_output: payload,
            pending_route_publication: serde_json::to_value(receipt)
                .map_err(|_| "local route receipt could not be staged")?,
        })
    }

    fn checked_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        let invalid = || "invalid local publication receipt".to_owned();
        if snapshot.workflow_id != self.workflow.definition.authored().id
            || !self.workflow.steps.contains(step)
            || step.step.id != execution.step_id
            || step.step.node_id != execution.node_id
            || execution.status != ExecutionStatus::Running
        {
            return Err(invalid());
        }
        let receipt: LocalRouteReceipt =
            serde_json::from_value(execution.pending_route_publication().ok_or_else(invalid)?)
                .map_err(|_| invalid())?;
        let payload = execution.accepted_output.as_ref().ok_or_else(invalid)?;
        if receipt.version != RECEIPT_VERSION
            || receipt.plan != self.plan
            || receipt.source != step.step.id
            || receipt.output != value_digest(payload).map_err(|_| invalid())?
        {
            return Err(invalid());
        }
        let Some(index) = receipt.selected else {
            return Ok(PublishedStepRoute::default());
        };
        let edge = self
            .outgoing(&step.step.id)
            .nth(index)
            .ok_or_else(invalid)?;
        let (to_step_id, label) = match &edge.target {
            TransitionTarget::Local {
                to_step_id, label, ..
            } => (to_step_id, label),
            TransitionTarget::Fanout {
                join_step_id,
                label,
                ..
            } => (join_step_id, label),
            TransitionTarget::CrossWorkflow {
                resume_step_id: Some(resume_step_id),
                label,
                ..
            } => (resume_step_id, label),
            _ => return Err(invalid()),
        };
        Ok(PublishedStepRoute {
            next_step_id: Some(to_step_id.clone()),
            transition_label: label.clone(),
        })
    }
}

impl MonitoredOutput for LocalRoutePublisher {
    fn validate_and_stage(
        &self,
        step: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        self.checked_stage(step, None, output)
    }

    fn requires_shared_staging(&self) -> bool {
        true
    }

    fn validate_in_session(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        output: Value,
    ) -> Result<StagedStepOutput, StepFailure> {
        self.checked_stage(step, Some(snapshot), output)
            .map_err(|message| StepFailure {
                kind: FailureKind::InvalidOutput,
                message,
                rerun_restart: None,
                teardown: None,
            })
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.checked_route(step, snapshot, execution)
            .map(|route| route.next_step_id)
    }

    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.checked_route(step, snapshot, execution)
    }

    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        let route = self.checked_route(step, snapshot, execution)?;
        let authored = self.workflow.definition.authored();
        let mut gates = authored
            .loop_metadata
            .iter()
            .flat_map(|metadata| &metadata.gates)
            .filter(|gate| gate.step_id == step.step.id.as_str());
        let gate = gates.next();
        if gates.next().is_some() {
            return Err("ambiguous review gate".into());
        }
        let accepted_review = if let Some(gate) = gate {
            Some(noko_session::AcceptedReviewReceipt {
                gate_id: gate.id.clone(),
                workflow_digest: super::rerun::history::commitment(
                    &serde_json::to_value(authored).map_err(|_| "workflow serialization failed")?,
                ),
                output_digest: super::rerun::history::commitment(
                    execution
                        .accepted_output
                        .as_ref()
                        .ok_or("accepted output missing")?,
                ),
            })
        } else {
            None
        };
        let receipt: LocalRouteReceipt = serde_json::from_value(
            execution
                .pending_route_publication()
                .ok_or("missing route receipt")?,
        )
        .map_err(|_| "invalid route receipt")?;
        let fanout = receipt
            .selected
            .and_then(|index| self.outgoing(&step.step.id).nth(index))
            .and_then(|edge| match &edge.target {
                TransitionTarget::Fanout {
                    fanout_decl,
                    target_step_id,
                    external_workflow_id,
                    ..
                } => Some(FanoutPublication {
                    declaration: (**fanout_decl).clone(),
                    target_step_id: target_step_id.clone(),
                    external: external_workflow_id.clone(),
                    // Binding checked read-only metadata for every declaration with
                    // concurrency above one. The publisher owns the same immutable
                    // validated workflow throughout its lifetime; serial waves do
                    // not require a read-only chain.
                    read_only: external_workflow_id.is_none(),
                    cross_workflow: false,
                }),
                TransitionTarget::CrossWorkflow {
                    workflow_id,
                    entry_step_id: Some(entry_step_id),
                    ..
                } => Some(FanoutPublication {
                    declaration: super::fanout::external::cross_workflow_declaration(),
                    target_step_id: entry_step_id.clone(),
                    external: Some(workflow_id.clone()),
                    read_only: false,
                    cross_workflow: true,
                }),
                _ => None,
            });
        Ok(StepPublication {
            deliver_accepted_output: fanout.is_none() && route.next_step_id.is_some(),
            fanout,
            accepted_review,
            route,
        })
    }
}

impl OutputContract {
    fn new(node: &NodeKind, payload: Option<&Value>) -> Result<Self, LocalRouteError> {
        let attrs = match node {
            NodeKind::Agent(node) => &node.attributes,
            NodeKind::Command(node) => &node.attributes,
            NodeKind::Container(node) => &node.attributes,
            NodeKind::Plugin(node) => &node.attributes,
            NodeKind::Projection(node) => &node.attributes,
            NodeKind::Sleep(node) => &node.attributes,
            NodeKind::Registry(node) => &node.attributes,
        };
        let output = payload
            .and_then(|payload| payload.get("output"))
            .or_else(|| attrs.get("outputSchema"));
        if output.is_some_and(|output| {
            output.get("deliverables").is_some() || output.get("projection").is_some()
        }) {
            return Err(LocalRouteError::UnsupportedOutput);
        }
        let field = |key| {
            output
                .and_then(|output| output.get(key))
                .or_else(|| attrs.get(key))
        };
        let schema = field("jsonSchema");
        if schema.is_some_and(|schema| !valid_schema(schema)) {
            return Err(LocalRouteError::UnsupportedOutput);
        }
        let from = field("jsonSchemaFrom")
            .map(|from| from.as_str().ok_or(LocalRouteError::UnsupportedOutput))
            .transpose()?
            .map(str::to_owned);
        Ok(Self {
            schema: schema.cloned(),
            from,
        })
    }

    fn validate(
        &self,
        step: &ValidatedStep,
        snapshot: Option<&SessionSnapshot>,
        payload: &Value,
        completed: bool,
    ) -> Result<(), String> {
        if !completed {
            return Err("local output reported an incomplete result".into());
        }
        let options = ValidatorOptions::default();
        if let Some(schema) = &self.schema {
            check_schema(schema, payload, &options)?;
        }
        if let Some(pointer) = &self.from {
            let snapshot = snapshot.ok_or("local dynamic output schema needs a session")?;
            let input = resolve_inbox(snapshot, &step.step.id)
                .map_err(|_| "local dynamic output schema input could not be resolved")?;
            let schema = input
                .pointer(pointer)
                .ok_or("local dynamic output schema is missing")?;
            if !valid_schema(schema)
                || serde_json::to_vec(schema)
                    .map_err(|_| "invalid local dynamic output schema")?
                    .len()
                    > MAX_DYNAMIC_SCHEMA_BYTES
            {
                return Err("invalid local dynamic output schema".into());
            }
            check_schema(schema, payload, &options)?;
        }
        Ok(())
    }
}

fn check_schema(schema: &Value, payload: &Value, options: &ValidatorOptions) -> Result<(), String> {
    if !payload.is_object() {
        return Err("local output failed its declared schema".into());
    }
    match validate_output(schema, payload, true, options) {
        Ok(ValidationStatus::Accepted) => Ok(()),
        _ => Err("local output failed its declared schema".into()),
    }
}

fn valid_schema(schema: &Value) -> bool {
    validate_output_schema(schema).is_ok() && schema.pointer("/properties/handover").is_none()
}

fn normalize(output: Value) -> Result<(Value, Map<String, Value>, bool), String> {
    let (payload, when, completed) = match output {
        Value::Object(mut fields) if fields.contains_key("when") => {
            let Some(Value::Object(when)) = fields.remove("when") else {
                return Err("local output when must contain boolean flags".into());
            };
            if when.values().any(|flag| !flag.is_boolean()) {
                return Err("local output when must contain boolean flags".into());
            }
            let completed = fields
                .remove("completionPassed")
                .map_or(Some(true), |value| value.as_bool())
                .ok_or("local output completion flag must be boolean")?;
            let payload = match fields.remove("payload") {
                Some(payload @ Value::Object(_)) => payload,
                Some(_) => return Err("local routed payload must be an object".into()),
                None => Value::Object(fields),
            };
            (payload, when, completed)
        }
        payload => (payload, Map::new(), true),
    };
    if payload.get("handover").is_some() {
        return Err("handover requires a dedicated publication driver".into());
    }
    Ok((payload, when, completed))
}

fn matches_label(
    label: Option<&TransitionLabel>,
    when: &Map<String, Value>,
    payload: &Value,
) -> bool {
    match label.map(TransitionLabel::as_str) {
        None | Some("always" | "true") => true,
        Some("never" | "false") => false,
        Some(label)
            if label
                .bytes()
                .any(|c| matches!(c, b'!' | b'(' | b')' | b'&' | b'|')) =>
        {
            noko_workflow::model::branch_label::evaluate_branch_label(label, when, payload)
                .unwrap_or(false)
        }
        Some(label) => {
            when.get(label)
                .or_else(|| payload.get(label))
                .and_then(Value::as_bool)
                == Some(true)
        }
    }
}

fn value_digest(value: &impl Serialize) -> Result<[u8; 32], serde_json::Error> {
    let mut canonical = serde_json::to_value(value)?;
    canonical.sort_all_objects();
    let bytes = serde_json::to_vec(&canonical)?;
    let mut hash = [0_u8; 32];
    hash.copy_from_slice(digest(&SHA256, &bytes).as_ref());
    Ok(hash)
}

#[cfg(test)]
mod negated_label_tests {
    use super::*;
    #[test]
    fn negated_flags_follow_upstream_precedence() {
        let label = TransitionLabel::new("!(needs_revision)").unwrap();
        let mut when = Map::new();
        let payload = serde_json::json!({"needs_revision":true});
        assert!(!matches_label(Some(&label), &when, &payload));
        when.insert("needs_revision".into(), Value::Bool(false));
        assert!(matches_label(Some(&label), &when, &payload));
        assert!(matches_label(
            Some(&label),
            &Map::new(),
            &serde_json::json!({})
        ));
        let compound = TransitionLabel::new("!(a || b)").unwrap();
        assert!(matches_label(
            Some(&compound),
            &Map::new(),
            &serde_json::json!({})
        ));
        assert!(!matches_label(
            Some(&compound),
            &Map::new(),
            &serde_json::json!({"b":true})
        ));
    }
}
