//! Pin the parent data used to build local branch inputs.
use super::WaveError;
use noko_session::{LocalFanoutWave, SessionSnapshot};
use noko_workflow::fanout::FanoutDeclaration;
use serde_json::{Value, json};

const MAX_INCLUDED_BYTES: usize = 1024 * 1024;

/// Capture branch input data before any reservation is published.
pub fn configure_local_wave(
    wave: &mut LocalFanoutWave,
    declaration: &FanoutDeclaration,
    parent: &SessionSnapshot,
    callee: Option<&noko_session::PinnedCallee>,
) -> Result<(), WaveError> {
    configure(wave, declaration, parent, callee, false)
}

/// Pin a cross-workflow call, which has its own depth bound and output mapping.
pub(crate) fn configure_cross_wave(
    wave: &mut LocalFanoutWave,
    declaration: &FanoutDeclaration,
    parent: &SessionSnapshot,
    callee: &noko_session::PinnedCallee,
) -> Result<(), WaveError> {
    configure(wave, declaration, parent, Some(callee), true)
}

fn configure(
    wave: &mut LocalFanoutWave,
    declaration: &FanoutDeclaration,
    parent: &SessionSnapshot,
    callee: Option<&noko_session::PinnedCallee>,
    cross_workflow: bool,
) -> Result<(), WaveError> {
    let variables = parent
        .variables
        .as_object()
        .ok_or(WaveError::InvalidBranchInput)?;
    if let Some(name) = &declaration.item_variable
        && (name.is_empty()
            || name == "fanout"
            || name == "stepOutputs"
            || variables.contains_key(name))
    {
        return Err(WaveError::InvalidBranchInput);
    }
    let mut outputs = Vec::new();
    let mut total = 0usize;
    for step_id in &declaration.include_step_outputs {
        let execution = parent
            .executions
            .iter()
            .rev()
            .find(|execution| &execution.step_id == step_id && execution.accepted_output.is_some())
            .ok_or(WaveError::MissingStepOutput)?;
        let output = execution
            .accepted_output
            .as_ref()
            .ok_or(WaveError::MissingStepOutput)?;
        let bytes = serde_json::to_vec(output)
            .map_err(|_| WaveError::StepOutputsTooLarge)?
            .len();
        total = total
            .checked_add(bytes)
            .ok_or(WaveError::StepOutputsTooLarge)?;
        // Hard reject instead of spilling: the pinned parent snapshot is the only
        // durable source of these values during replay.
        if total > MAX_INCLUDED_BYTES {
            return Err(WaveError::StepOutputsTooLarge);
        }
        outputs.push(noko_session::PinnedStepOutput {
            step_id: step_id.clone(),
            execution_id: execution.execution_id.clone(),
            sha256: noko_session::dispatch_digest(output),
            bytes,
        });
    }
    if !outputs.is_empty() && variables.contains_key("stepOutputs") {
        return Err(WaveError::InvalidBranchInput);
    }
    let mut declaration_json =
        json!({"declaration": declaration, "targetStepId": wave.entry, "joinStepId": wave.join});
    if let Some(pin) = callee {
        declaration_json["externalWorkflowId"] = json!(pin.workflow_id);
        wave.entry = pin.entry_step_id.clone();
    }
    let declaration_digest = noko_session::dispatch_digest(&declaration_json);
    let variables_digest = noko_session::dispatch_digest(&parent.variables);
    let chain = super::external::external_nested::chain(parent)
        .map_err(|_| WaveError::InvalidBranchInput)?;
    let depth = if callee.is_some() {
        chain.len() + 1
    } else {
        chain.len().max(1)
    };
    let maximum = if callee.is_some() && !cross_workflow {
        noko_session::MAX_EXTERNAL_DEPTH
    } else {
        noko_session::MAX_CROSS_WORKFLOW_DEPTH
    };
    if depth > maximum as usize {
        return Err(WaveError::InvalidBranchInput);
    }
    let parent_pin_digest = if depth > 1 {
        Some(noko_session::dispatch_digest(&serde_json::json!(chain)))
    } else {
        None
    };
    for branch in &mut wave.branches {
        let metadata = &branch.reservation.metadata;
        let read_ids = |key: &str| -> Result<Vec<String>, WaveError> {
            serde_json::from_value(metadata.get(key).cloned().unwrap_or_else(|| json!([])))
                .map_err(|_| WaveError::InvalidBranchInput)
        };
        let dispatch = noko_session::LocalFanoutDispatch {
            group_id: wave.group.clone(),
            index: branch.index,
            dispatch_version: 2,
            branch_id: metadata
                .get("branchId")
                .and_then(Value::as_str)
                .ok_or(WaveError::InvalidBranchInput)?
                .to_owned(),
            depends_on: read_ids("dependsOn")?,
            pre_completed_depends_on: read_ids("preCompletedDependsOn")?,
            completed_branch_ids_digest: metadata
                .get("completedBranchIdsDigest")
                .and_then(Value::as_str)
                .map(str::to_owned),
            item_variable: declaration.item_variable.clone(),
            variables_digest: variables_digest.clone(),
            step_outputs: outputs.clone(),
            declaration_digest: declaration_digest.clone(),
            shared_workspace: declaration
                .write_ownership
                .as_ref()
                .is_some_and(|ownership| {
                    ownership.mode
                        == noko_workflow::fanout::FanoutWriteOwnershipMode::SharedWorkspace
                }),
            cross_workflow,
            callee: callee.cloned(),
            depth: depth as u32,
            parent_pin_digest: parent_pin_digest.clone(),
        };
        branch.reservation.metadata = dispatch.to_metadata();
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runner::fanout::{local_journal_wave, plan_wave};
    use noko_session::{ExecutionId, SessionId, SessionStatus};
    use noko_workflow::model::{StepId, WorkflowId};

    fn setup() -> (SessionSnapshot, LocalFanoutWave, FanoutDeclaration) {
        let id = SessionId::new("parent").unwrap();
        let now = chrono::Utc::now();
        let parent = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: Some(StepId::new("src").unwrap()),
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({"existing": 1}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let decl = FanoutDeclaration {
            group_id: Some("group".into()),
            items_from: Some("/items".into()),
            ..Default::default()
        };
        let input = json!({"items":[42]});
        let planned = plan_wave(&decl, &input, 1).unwrap();
        let step = StepId::new("join").unwrap();
        let wave = local_journal_wave(
            &planned,
            &id,
            &ExecutionId::new("execution").unwrap(),
            &step,
            &step,
            &input,
        )
        .unwrap();
        (parent, wave, decl)
    }

    #[test]
    fn existing_parent_variable_collision_rejected() {
        let (parent, mut wave, mut decl) = setup();
        decl.item_variable = Some("existing".into());
        assert!(matches!(
            configure_local_wave(&mut wave, &decl, &parent, None),
            Err(WaveError::InvalidBranchInput)
        ));
    }

    #[test]
    fn missing_step_output_rejected_at_runtime() {
        let (parent, mut wave, mut decl) = setup();
        decl.include_step_outputs
            .push(StepId::new("missing").unwrap());
        assert!(matches!(
            configure_local_wave(&mut wave, &decl, &parent, None),
            Err(WaveError::MissingStepOutput)
        ));
    }
    #[test]
    fn shared_workspace_is_pinned_in_dispatch() {
        let (parent, mut wave, mut decl) = setup();
        decl.write_ownership = Some(noko_workflow::fanout::FanoutWriteOwnership {
            mode: noko_workflow::fanout::FanoutWriteOwnershipMode::SharedWorkspace,
            paths: vec![],
            directories: vec![],
        });
        configure_local_wave(&mut wave, &decl, &parent, None).unwrap();
        let dispatch = noko_session::LocalFanoutDispatch::from_metadata(
            &wave.branches[0].reservation.metadata,
        )
        .unwrap();
        assert!(dispatch.shared_workspace);
    }
    #[test]
    fn external_nested_dispatch_pins_depth_and_parent_chain_digest() {
        let (mut parent, mut wave, decl) = setup();
        let pin = noko_session::PinnedCallee {
            workflow_id: WorkflowId::new("outer").unwrap(),
            entry_step_id: StepId::new("entry").unwrap(),
            definition_digest: "a".repeat(64),
            authority: "owner".into(),
        };
        parent.metadata = json!({"externalRootWorkflowId":"root", "externalPinChain":[pin]});
        let next = noko_session::PinnedCallee {
            workflow_id: WorkflowId::new("inner").unwrap(),
            entry_step_id: StepId::new("entry").unwrap(),
            definition_digest: "b".repeat(64),
            authority: "owner".into(),
        };
        configure_local_wave(&mut wave, &decl, &parent, Some(&next)).unwrap();
        let dispatch = noko_session::LocalFanoutDispatch::from_metadata(
            &wave.branches[0].reservation.metadata,
        )
        .unwrap();
        assert_eq!(dispatch.depth, 2);
        assert_eq!(
            dispatch.parent_pin_digest,
            Some(noko_session::dispatch_digest(
                &parent.metadata["externalPinChain"]
            ))
        );
        assert_eq!(dispatch.callee, Some(next));
    }
}
