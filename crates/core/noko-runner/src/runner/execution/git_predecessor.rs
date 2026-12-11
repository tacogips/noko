//! Authenticate a transport's direct Commit delivery only after reservation.
use noko_session::{
    GitAttemptRecord, GitCommitPredecessorReceipt, GitCommitPredecessorRequest,
    GitFinalizationStore, GitRoute, MessageDeliveryKind, MessageLifecycleStatus, SessionSnapshot,
};

pub(super) fn read(
    store: &dyn GitFinalizationStore,
    snapshot: &SessionSnapshot,
    record: &GitAttemptRecord,
    unfenced: bool,
) -> Option<GitCommitPredecessorReceipt> {
    // `unfenced` marks a claimed run reading through a store that does not bind
    // the claim generation. A claim-fenced store supplies its own generation;
    // never substitute a caller-provided one or downgrade to legacy.
    if unfenced || !matches!(record.binding.route, GitRoute::Push | GitRoute::Publish) {
        return None;
    }
    let active = snapshot.executions.last()?;
    let mut deliveries = snapshot.messages.iter().filter(|message| {
        message.to_step_id == active.step_id
            && message.lifecycle_status == MessageLifecycleStatus::Delivered
    });
    let delivery = deliveries.next()?;
    if deliveries.next().is_some() || delivery.delivery_kind != MessageDeliveryKind::Direct {
        return None;
    }
    let mut sources = snapshot.executions.iter().filter(|execution| {
        execution.execution_id == delivery.source_step_execution_id
            && execution.step_id == delivery.from_step_id
    });
    let source = sources.next()?;
    if sources.next().is_some() {
        return None;
    }
    let request = GitCommitPredecessorRequest {
        transport: record.binding.clone(),
        claim_generation: None,
        commit_step_id: source.step_id.to_string(),
        commit_node_id: source.node_id.to_string(),
        commit_execution_id: source.execution_id.clone(),
        communication_id: delivery.communication_id.clone(),
    };
    // Read failure is a denial, not authority to dispatch an effect.
    store
        .git_commit_predecessor_receipt(&request)
        .ok()
        .flatten()
}
