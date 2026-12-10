//! Deterministic child snapshots.
use serde_json::Value;
/// Construct the same initial child snapshot on every admission replay.
pub fn local_child_initial(
    parent: &noko_session::SessionSnapshot,
    wave: &noko_session::LocalFanoutWave,
    branch: &noko_session::LocalFanoutBranch,
) -> Result<noko_session::SessionSnapshot, noko_session::StoreError> {
    let started_at = parent
        .executions
        .iter()
        .find(|e| e.execution_id == wave.execution)
        .ok_or(noko_session::StoreError::InvocationConflict)?
        .started_at;
    let v2 = if branch.reservation.metadata.get("dispatchVersion").is_some() {
        Some(noko_session::LocalFanoutDispatch::from_metadata(
            &branch.reservation.metadata,
        )?)
    } else {
        None
    };
    let cross_workflow = v2.as_ref().is_some_and(|dispatch| dispatch.cross_workflow);
    let mut variables = if let Some(dispatch) = &v2 {
        if noko_session::dispatch_digest(&parent.variables) != dispatch.variables_digest {
            return Err(noko_session::StoreError::InvocationConflict);
        }
        if dispatch.cross_workflow {
            // The callee receives the handoff output as its runtime variables.
            wave.input
                .as_object()
                .cloned()
                .ok_or(noko_session::StoreError::InvocationConflict)?
        } else if dispatch.callee.is_some() {
            serde_json::Map::new()
        } else {
            parent
                .variables
                .as_object()
                .cloned()
                .ok_or(noko_session::StoreError::InvocationConflict)?
        }
    } else {
        match branch.reservation.metadata.get("variables") {
            Some(Value::Object(values)) => values.clone(),
            Some(_) => return Err(noko_session::StoreError::InvocationConflict),
            None => serde_json::Map::new(),
        }
    };
    if !cross_workflow {
        variables.insert("fanout".into(), serde_json::json!({"groupId": wave.group, "index": branch.index, "item": branch.item, "context": wave.context}));
    }
    let workflow_id = v2
        .as_ref()
        .and_then(|d| d.callee.as_ref())
        .map_or_else(|| parent.workflow_id.clone(), |pin| pin.workflow_id.clone());
    let mut chain = super::external::external_nested::chain(parent)?;
    let mut metadata = serde_json::json!({});
    for field in ["externalRootWorkflowId", "externalPinChain"] {
        if let Some(value) = parent.metadata.get(field) {
            metadata[field] = value.clone();
        }
    }
    if cross_workflow {
        metadata[noko_session::CROSS_WORKFLOW_CALLEE_KEY] = Value::Bool(true);
        // A caller launched without the default loop guard keeps it off here.
        let guard = crate::loop_guard::DISABLE_DEFAULT_GUARD_KEY;
        if let Some(value) = parent.metadata.get(guard) {
            metadata[guard] = value.clone();
        }
    }
    if let Some(dispatch) = v2 {
        // Local branches inside a cross-workflow callee run its pinned definition.
        if dispatch.callee.is_none() && noko_session::records_callee_route(&parent.metadata) {
            metadata[noko_session::CROSS_WORKFLOW_BRANCH_KEY] = Value::Bool(true);
        }
        if let Some(pin) = &dispatch.callee {
            let expected_depth = chain.len() + 1;
            let expected_parent = (!chain.is_empty())
                .then(|| noko_session::dispatch_digest(&serde_json::json!(chain)));
            if dispatch.depth as usize != expected_depth
                || dispatch.parent_pin_digest != expected_parent
            {
                return Err(noko_session::StoreError::InvocationConflict);
            }
            if chain.is_empty() {
                metadata["externalRootWorkflowId"] = serde_json::json!(parent.workflow_id);
            }
            chain.push(pin.clone());
            metadata["externalPinChain"] = serde_json::json!(chain);
        }
        if let Some(name) = dispatch.item_variable
            && variables.insert(name, branch.item.clone()).is_some()
        {
            return Err(noko_session::StoreError::InvocationConflict);
        }
        let mut outputs = serde_json::Map::new();
        for pin in dispatch.step_outputs {
            let output = parent
                .executions
                .iter()
                .find(|execution| {
                    execution.execution_id == pin.execution_id && execution.step_id == pin.step_id
                })
                .and_then(|execution| execution.accepted_output.as_ref())
                .ok_or(noko_session::StoreError::InvocationConflict)?;
            if serde_json::to_vec(output)
                .map_err(|_| noko_session::StoreError::InvocationConflict)?
                .len()
                != pin.bytes
                || noko_session::dispatch_digest(output) != pin.sha256
                || outputs
                    .insert(pin.step_id.as_str().to_owned(), output.clone())
                    .is_some()
            {
                return Err(noko_session::StoreError::InvocationConflict);
            }
        }
        if !outputs.is_empty()
            && variables
                .insert("stepOutputs".into(), Value::Object(outputs))
                .is_some()
        {
            return Err(noko_session::StoreError::InvocationConflict);
        }
    } else {
        if let Some(name) = branch
            .reservation
            .metadata
            .get("itemVariable")
            .and_then(Value::as_str)
            && variables
                .insert(name.to_owned(), branch.item.clone())
                .is_some()
        {
            return Err(noko_session::StoreError::InvocationConflict);
        }
        if let Some(outputs) = branch
            .reservation
            .metadata
            .get("stepOutputs")
            .and_then(Value::as_object)
            && !outputs.is_empty()
            && variables
                .insert("stepOutputs".into(), Value::Object(outputs.clone()))
                .is_some()
        {
            return Err(noko_session::StoreError::InvocationConflict);
        }
    }
    Ok(noko_session::SessionSnapshot {
        session_id: branch.reservation.child_session_id.clone(),
        root_session_id: parent.root_session_id.clone(),
        parent_session_id: Some(parent.session_id.clone()),
        workflow_id,
        status: noko_session::SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(wave.entry.clone()),
        created_at: started_at,
        updated_at: started_at,
        executions: Vec::new(),
        messages: Vec::new(),
        variables: Value::Object(variables),
        recovery_lineage: None,
        metadata,
    })
}
