//! Principal-scoped read projection over persisted runtime snapshots.
use std::sync::Arc;

use noko_session::model::SessionId;
use noko_store_sqlite::SqliteStore;

use super::{
    ExecutionPrincipal, ExecutionRejection, WorkflowExecutionNodeSummary,
    WorkflowExecutionSessionSummary, WorkflowExecutionSummary, WorkflowExecutionTransitionSummary,
};

/// Reusable read half of a host's execution provider.
pub struct SqliteExecutionReader {
    store: Arc<SqliteStore>,
}

impl SqliteExecutionReader {
    /// Use the same admitted runtime store as the execution host.
    #[must_use]
    pub fn new(store: Arc<SqliteStore>) -> Self {
        Self { store }
    }

    /// Project an execution only for its exact persisted authenticated owner.
    /// Every representable `Scope` includes read access; the GraphQL root also
    /// checks the scope before dispatch.
    pub fn workflow_execution(
        &self,
        principal: &ExecutionPrincipal,
        id: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        let Ok(id) = SessionId::new(id) else {
            return Ok(None);
        };
        let owned = self
            .store
            .load_owned_snapshot(&id, principal.id())
            .map_err(|_| ExecutionRejection {
                code: "EXECUTION_READ_FAILED".into(),
                message: "Unable to read workflow execution".into(),
            })?;
        Ok(owned.map(|(workflow_name, snapshot)| {
            let transitions = snapshot
                .executions
                .iter()
                .map(|execution| WorkflowExecutionTransitionSummary {
                    when: execution
                        .selected_transition_label()
                        .map(|label| label.as_str().to_owned()),
                })
                .collect();
            let node_executions = snapshot
                .executions
                .iter()
                .map(|execution| WorkflowExecutionNodeSummary {
                    node_exec_id: execution.execution_id.as_str().to_owned(),
                })
                .collect();
            WorkflowExecutionSummary {
                session: WorkflowExecutionSessionSummary {
                    session_id: snapshot.session_id.as_str().to_owned(),
                    workflow_name,
                    workflow_id: snapshot.workflow_id.as_str().to_owned(),
                    transitions,
                },
                node_executions,
            }
        }))
    }
}
