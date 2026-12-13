//! Durable, validated operator launch overrides.
use super::*;
use noko_sqlitex::turso::params;
use noko_workflow::instance::{AgentSandbox, NodePatch};
use serde_json::Value;
use std::collections::BTreeMap;

pub(super) const DISABLED_LOOP_GUARD_MAX_STEPS: u64 = 1_000_000;

pub(super) fn validate_artifact_binding(
    current: Option<&Value>,
    witness: &Value,
    admission: Option<&Value>,
) -> Result<(), ExecutionRejection> {
    if admission.and_then(|value| value.get("artifactBinding")) != current
        || witness.get("artifactBinding") != current
    {
        return Err(unavailable());
    }
    Ok(())
}

#[cfg(test)]
mod artifact_binding_tests {
    use super::*;
    #[test]
    fn recovery_rejects_attachment_binding_drift_and_missing_admission() {
        let original = json!({"node": [{"sha256": "original"}]});
        let changed = json!({"node": [{"sha256": "changed"}]});
        let witness = json!({"artifactBinding": original});
        let admission = witness.clone();
        assert!(validate_artifact_binding(Some(&original), &witness, Some(&admission)).is_ok());
        assert!(validate_artifact_binding(Some(&changed), &witness, Some(&admission)).is_err());
        assert!(validate_artifact_binding(Some(&original), &witness, None).is_err());
        assert!(validate_artifact_binding(None, &witness, Some(&admission)).is_err());
        assert!(validate_artifact_binding(None, &json!({}), Some(&json!({}))).is_ok());
    }
}

pub(super) fn instance_binding(identity: &str, digest: &str, trusted: &TrustedWorkflow) -> Value {
    let effective = json!({"identity": identity, "instanceDigest": digest, "definition": trusted.definition.authored(), "payloads": trusted.payloads, "maxLoopIterations": trusted.max_loop_iterations});
    json!({"identity": identity, "instanceDigest": digest, "sha256": noko_runner::runner::rerun::history::commitment(&effective)})
}

pub(super) fn validate_instance_binding(
    identity: Option<&str>,
    digest: Option<&str>,
    trusted: &TrustedWorkflow,
    witness: &Value,
    admission: Option<&Value>,
) -> Result<Option<Value>, ExecutionRejection> {
    let recorded = witness.get("instanceBinding");
    let admitted = admission.and_then(|value| value.get("instanceBinding"));
    match identity {
        None if digest.is_none() && recorded.is_none() && admitted.is_none() => Ok(None),
        Some(identity) if !identity.is_empty() && digest.is_some_and(valid_instance_digest) => {
            let expected = instance_binding(identity, digest.ok_or_else(unavailable)?, trusted);
            if recorded == Some(&expected) && admitted == Some(&expected) {
                Ok(Some(expected))
            } else {
                Err(unavailable())
            }
        }
        _ => Err(unavailable()),
    }
}

pub(super) fn valid_instance_digest(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[derive(Clone, Default)]
pub(super) struct LaunchOverrides {
    pub node_patch: BTreeMap<noko_workflow::model::NodeId, NodePatch>,
    pub max_concurrency: Option<u32>,
    pub disable_default_loop_guard: bool,
    pub entry_step: Option<noko_workflow::model::StepId>,
}
impl LaunchOverrides {
    pub fn parse(
        input: &ExecuteWorkflowInput,
        options: &ExecuteWorkflowOptionsInput,
        trusted: &TrustedWorkflow,
    ) -> Result<Self, ExecutionRejection> {
        let invalid = || reject("INVALID_EXECUTION", "Invalid launch override");
        let mut node_patch = BTreeMap::new();
        if let Some(raw) = &input.node_patch {
            let value = raw.to_value().into_json().map_err(|_| invalid())?;
            let object = value.as_object().ok_or_else(invalid)?;
            for (id, value) in object {
                let id = noko_workflow::model::NodeId::new(id).map_err(|_| invalid())?;
                let patch = NodePatch::decode(value.clone()).map_err(|_| invalid())?;
                if patch == NodePatch::default() {
                    continue;
                }
                let authored = trusted
                    .payloads
                    .get(&id)
                    .and_then(Value::as_object)
                    .ok_or_else(invalid)?;
                if patch.sandbox.is_some() && authored.contains_key("sandbox") {
                    return Err(invalid());
                }
                if let Some(mode) = &patch.agent_sandbox {
                    let rank = |mode: &AgentSandbox| match mode {
                        AgentSandbox::ReadOnly => 0,
                        AgentSandbox::WorkspaceWrite => 1,
                        AgentSandbox::DangerFullAccess => 2,
                    };
                    let original = authored
                        .get("agentSandbox")
                        .map(|v| serde_json::from_value::<AgentSandbox>(v.clone()))
                        .transpose()
                        .map_err(|_| invalid())?
                        .unwrap_or(AgentSandbox::ReadOnly);
                    if rank(mode) > rank(&original) {
                        return Err(invalid());
                    }
                }
                node_patch.insert(id, patch);
            }
        }
        let max_concurrency = input
            .max_concurrency
            .map(|n| {
                u32::try_from(n)
                    .ok()
                    .filter(|n| (1..=256).contains(n))
                    .ok_or_else(invalid)
            })
            .transpose()?;
        let disabled = input.disable_default_loop_guard.unwrap_or(false);
        if disabled && (input.max_steps.is_some() || input.max_loop_iterations.is_some()) {
            return Err(invalid());
        }
        let entry_step = options
            .entry_step
            .as_ref()
            .map(|id| noko_workflow::model::StepId::new(id).map_err(|_| invalid()))
            .transpose()?;
        let result = Self {
            node_patch,
            max_concurrency,
            disable_default_loop_guard: disabled,
            entry_step,
        };
        result.apply_payloads(&trusted.payloads)?;
        Ok(result)
    }
    pub fn apply_payloads(
        &self,
        payloads: &NodePayloads,
    ) -> Result<NodePayloads, ExecutionRejection> {
        let patches = self
            .node_patch
            .iter()
            .map(|(id, patch)| (id.as_str().to_owned(), patch.clone()))
            .collect();
        let raw = payloads
            .iter()
            .map(|(id, value)| (id.as_str().to_owned(), value.clone()))
            .collect();
        let patched = noko_workflow::instance::apply_node_patches(&patches, &raw)
            .map_err(|_| reject("INVALID_EXECUTION", "Invalid node patch"))?;
        patched
            .into_iter()
            .map(|(id, value)| {
                noko_workflow::model::NodeId::new(id)
                    .map(|id| (id, value))
                    .map_err(|_| reject("INVALID_EXECUTION", "Invalid node id"))
            })
            .collect()
    }
    pub fn is_default(&self) -> bool {
        self.node_patch.is_empty()
            && self.max_concurrency.is_none()
            && !self.disable_default_loop_guard
            && self.entry_step.is_none()
    }
    pub fn to_json(&self) -> Value {
        json!({"version":1,"nodePatch":self.node_patch,"maxConcurrency":self.max_concurrency,"disableDefaultLoopGuard":self.disable_default_loop_guard,"entryStep":self.entry_step})
    }
    pub fn digest(&self) -> String {
        noko_runner::runner::rerun::history::commitment(&self.to_json())
    }
}

pub(super) fn recover(
    metadata: &Value,
    witness: &Value,
    admission: Option<&Value>,
) -> Result<Option<LaunchOverrides>, ExecutionRejection> {
    let marker = metadata.get("_nokoLaunchOverridesVersion");
    let witness_copy = witness.get("launchOverrides");
    let admission_copy = admission.and_then(|v| v.get("launchOverrides"));
    let digest = admission.and_then(|v| v.get("launchOverridesSha256"));
    // The runner reads this flag from session metadata, so it must repeat the
    // committed override exactly.
    let guard = metadata.get(noko_runner::loop_guard::DISABLE_DEFAULT_GUARD_KEY);
    if marker.is_none()
        && guard.is_none()
        && witness_copy.is_none()
        && admission_copy.is_none()
        && digest.is_none()
        && metadata.get("_nokoEntryStep").is_none()
    {
        return Ok(None);
    }
    let value = witness_copy.ok_or_else(unavailable)?;
    if marker.and_then(Value::as_u64) != Some(1)
        || admission_copy != Some(value)
        || digest.and_then(Value::as_str)
            != Some(noko_runner::runner::rerun::history::commitment(value).as_str())
    {
        return Err(unavailable());
    }
    let obj = value.as_object().ok_or_else(unavailable)?;
    if obj.len() != 5 || obj.get("version").and_then(Value::as_u64) != Some(1) {
        return Err(unavailable());
    }
    let node_patch: BTreeMap<noko_workflow::model::NodeId, NodePatch> =
        serde_json::from_value(obj.get("nodePatch").cloned().ok_or_else(unavailable)?)
            .map_err(|_| unavailable())?;
    let max_concurrency: Option<u32> =
        serde_json::from_value(obj.get("maxConcurrency").cloned().ok_or_else(unavailable)?)
            .map_err(|_| unavailable())?;
    if max_concurrency.is_some_and(|v| !(1..=256).contains(&v)) {
        return Err(unavailable());
    }
    let disable_default_loop_guard = obj
        .get("disableDefaultLoopGuard")
        .and_then(Value::as_bool)
        .ok_or_else(unavailable)?;
    let entry_step: Option<noko_workflow::model::StepId> =
        serde_json::from_value(obj.get("entryStep").cloned().ok_or_else(unavailable)?)
            .map_err(|_| unavailable())?;
    if guard != disable_default_loop_guard.then_some(&Value::Bool(true))
        || metadata.get("_nokoEntryStep") != entry_step.as_ref().map(|_| &obj["entryStep"])
    {
        return Err(unavailable());
    }
    let result = LaunchOverrides {
        node_patch,
        max_concurrency,
        disable_default_loop_guard,
        entry_step,
    };
    if result.is_default() || result.to_json() != *value {
        return Err(unavailable());
    }
    Ok(Some(result))
}

/// Forward every driver operation while constraining newly published fanout waves.
pub(in crate::execution) struct CappedDriver<'a> {
    pub inner: &'a dyn noko_runner::runner::execution::StepExecutionDriver,
    pub cap: usize,
}
impl noko_runner::runner::execution::StepExecutionDriver for CappedDriver<'_> {
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.inner.end_session_run(session);
    }

    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.inner.fanout_workspace_root()
    }

    fn callee_launch_limits(&self) -> noko_runner::runner::execution::CalleeLaunchLimits {
        self.inner.callee_launch_limits()
    }

    fn external_callees(
        &self,
    ) -> Option<&dyn noko_runner::runner::fanout::external::ExternalCalleeResolver> {
        self.inner.external_callees()
    }
    fn max_fanout_concurrency(&self) -> usize {
        self.inner.max_fanout_concurrency().min(self.cap)
    }
    fn requires_teardown_proof(&self) -> bool {
        self.inner.requires_teardown_proof()
    }
    fn requires_step_teardown_proof(&self, step: &noko_workflow::validate::ValidatedStep) -> bool {
        self.inner.requires_step_teardown_proof(step)
    }
    fn supports_step_timeout(&self, step: &noko_workflow::validate::ValidatedStep) -> bool {
        self.inner.supports_step_timeout(step)
    }
    fn supports_workflow_step_timeout(
        &self,
        workflow: &ValidatedWorkflow,
        step: &noko_workflow::validate::ValidatedStep,
    ) -> bool {
        self.inner.supports_workflow_step_timeout(workflow, step)
    }
    fn history_input(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
    ) -> Option<Value> {
        self.inner.history_input(step, snapshot)
    }
    fn is_monitored_route(&self, step: &noko_workflow::validate::ValidatedStep) -> bool {
        self.inner.is_monitored_route(step)
    }
    fn is_native_route(&self, step: &noko_workflow::validate::ValidatedStep) -> bool {
        self.inner.is_native_route(step)
    }
    fn record_git_route(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
        id: &noko_session::ExecutionId,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<(), noko_runner::runner::execution::StepFailure> {
        self.inner.record_git_route(step, snapshot, id, claim)
    }
    fn git_attempt_request(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
        id: &noko_session::ExecutionId,
    ) -> Result<Option<noko_session::GitAttemptRequest>, noko_runner::runner::execution::StepFailure>
    {
        self.inner.git_attempt_request(step, snapshot, id)
    }
    fn execute_git_attempt<'a>(
        &'a self,
        step: &'a noko_workflow::validate::ValidatedStep,
        snapshot: &'a SessionSnapshot,
        record: &'a noko_session::GitAttemptRecord,
        cancel: CancellationToken,
    ) -> noko_runner::runner::execution::GitAttemptFuture<'a> {
        self.inner
            .execute_git_attempt(step, snapshot, record, cancel)
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a noko_workflow::validate::ValidatedStep,
        snapshot: &'a SessionSnapshot,
        id: &'a noko_session::ExecutionId,
        cancel: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_runner::runner::execution::StagedStepOutput,
                        noko_runner::runner::execution::StepFailure,
                    >,
                > + Send
                + 'a,
        >,
    > {
        self.inner.execute_and_validate(step, snapshot, id, cancel)
    }
    fn execute_owned<'a>(
        &'a self,
        step: &'a noko_workflow::validate::ValidatedStep,
        snapshot: &'a SessionSnapshot,
        id: &'a noko_session::ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a noko_runner::runner::execution::OwnedPluginExecution>,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_runner::runner::execution::StagedStepOutput,
                        noko_runner::runner::execution::StepFailure,
                    >,
                > + Send
                + 'a,
        >,
    > {
        self.inner.execute_owned(step, snapshot, id, cancel, owned)
    }
    fn execute_claimed_owned<'a>(
        &'a self,
        step: &'a noko_workflow::validate::ValidatedStep,
        snapshot: &'a SessionSnapshot,
        id: &'a noko_session::ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a noko_runner::runner::execution::OwnedPluginExecution>,
        claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_runner::runner::execution::StagedStepOutput,
                        noko_runner::runner::execution::StepFailure,
                    >,
                > + Send
                + 'a,
        >,
    > {
        self.inner
            .execute_claimed_owned(step, snapshot, id, cancel, owned, claim)
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a noko_workflow::validate::ValidatedStep,
        snapshot: &'a SessionSnapshot,
        id: &'a noko_session::ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn noko_runner::runner::dispatch::MonitoredOutput,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_runner::runner::execution::StagedStepOutput,
                        noko_runner::runner::execution::StepFailure,
                    >,
                > + Send
                + 'a,
        >,
    > {
        self.inner
            .execute_with_publication(step, snapshot, id, cancel, output)
    }
    fn publish(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &noko_session::StepExecution,
    ) -> Result<Option<noko_workflow::model::StepId>, String> {
        self.inner.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &noko_session::StepExecution,
    ) -> Result<noko_runner::runner::execution::PublishedStepRoute, String> {
        self.inner.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &noko_session::StepExecution,
    ) -> Result<noko_runner::runner::execution::StepPublication, String> {
        self.inner.publish_step(step, snapshot, execution)
    }
}

/// Verify the exact persisted route identity for each completed or active execution.
pub(super) fn route_history_matches(
    store: &SqliteStore,
    expected: &SessionSnapshot,
    owner: &str,
    routes: &[(&noko_session::ExecutionId, &str)],
) -> Result<bool, StoreError> {
    use noko_session::RuntimeTx;
    store.immediate_transaction(|tx| {
        let owned: bool = tx.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2)",
            params![expected.session_id.as_str(), owner], |row| row.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(|error| StoreError::Backend(error.to_string()))?;
        if !owned || tx.load_snapshot_tx(&expected.session_id)? != *expected { return Ok(false); }
        for (execution, identity) in routes {
            let matches: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_execution_routes WHERE session_id=?1 AND execution_id=?2 AND identity=?3)",
                params![expected.session_id.as_str(), execution.as_str(), *identity], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(|error| StoreError::Backend(error.to_string()))?;
            if !matches { return Ok(false); }
        }
        Ok(true)
    })
}
