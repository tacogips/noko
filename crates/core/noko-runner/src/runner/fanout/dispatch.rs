//! Local fanout journal reservations.
use super::FanoutWave;
use serde_json::Value;
/// Convert a planned wave into concrete immutable local journal reservations.
/// Pin this complete wave atomically and retain the same value on replay.
pub fn local_journal_wave(
    wave: &FanoutWave,
    parent: &noko_session::SessionId,
    execution: &noko_session::ExecutionId,
    join: &noko_workflow::model::StepId,
    entry: &noko_workflow::model::StepId,
    input: &Value,
) -> Result<noko_session::LocalFanoutWave, noko_session::StoreError> {
    let branches = wave
        .branches
        .iter()
        .map(|branch| {
            let branch_id = format!("{}:{}{}", wave.group_id.len(), wave.group_id, branch.id);
            let key = noko_session::InvocationKey::derive(parent, execution, &branch_id);
            let child_session_id = noko_session::SessionId::new(format!("fanout-{}", key.0))
                .map_err(|_| noko_session::StoreError::InvalidId)?;
            Ok(noko_session::LocalFanoutBranch {
                index: branch.index,
                item: branch.item.clone(),
                reservation: noko_session::NestedReservation {
                    key,
                    parent_session_id: parent.clone(),
                    source_step_execution_id: execution.clone(),
                    branch_id,
                    kind: noko_session::NestedInvocationKind::Fanout,
                    child_session_id,
                    metadata: serde_json::json!({
                        "groupId": wave.group_id,
                        "index": branch.index,
                        "branchId": branch.id,
                        "dependsOn": branch.depends_on,
                        "preCompletedDependsOn": branch.pre_completed_depends_on,
                        "completedBranchIdsDigest": wave.completed_branch_ids_digest,
                    }),
                },
            })
        })
        .collect::<Result<Vec<_>, noko_session::StoreError>>()?;
    Ok(noko_session::LocalFanoutWave {
        execution: execution.clone(),
        group: wave.group_id.clone(),
        join: join.clone(),
        entry: entry.clone(),
        input: input.clone(),
        context: wave.context.clone(),
        failure_policy: None,
        concurrency: wave.concurrency,
        branches,
    })
}
