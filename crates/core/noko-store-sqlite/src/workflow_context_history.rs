//! Bounded owner- and source-bound reads of terminal workflow sessions.
use crate::{SqliteStore, session};
use noko_session::{SessionId, SessionSnapshot, StoreError};
use noko_sqlitex::turso::params;
use noko_workflow::model::WorkflowId;

impl SqliteStore {
    /// Read at most 100 terminal sessions for an owner, workflow and admitted origin.
    ///
    /// Source authority comes exclusively from the immutable `workflowSource` admission,
    /// never the mutable snapshot metadata. The producer must bind this record to the
    /// exact source admitted for execution.
    pub fn recent_workflow_context_history(
        &self,
        owner: &str,
        workflow: &WorkflowId,
        origin: &str,
        exclude: &SessionId,
        limit: usize,
    ) -> Result<Vec<SessionSnapshot>, StoreError> {
        if owner.is_empty() || origin.is_empty() || limit > 100 {
            return Err(StoreError::InvalidId);
        }
        self.transaction(|tx| {
            let mut statement = tx.connection().prepare(
                "SELECT s.session_id FROM workflow_runtime_snapshots s
                 JOIN workflow_execution_owners o ON o.session_id=s.session_id
                 JOIN workflow_execution_admissions a ON a.session_id=s.session_id
                 WHERE o.owner=?1 AND s.session_id!=?2
                   AND json_extract(s.header_json,'$.workflowId')=?3
                   AND json_extract(s.header_json,'$.status') IN ('completed','failed','cancelled')
                   AND json_extract(a.admission_json,'$.version')=3
                   AND json_extract(a.admission_json,'$.workflowSource.originId')=?4
                   AND json_type(a.admission_json,'$.workflowSource.mutableRegistryDigest')='text'
                   AND json_type(a.admission_json,'$.workflowSource.definitionRevision')='text'
                   AND length(json_extract(a.admission_json,'$.workflowSource.mutableRegistryDigest'))>0
                   AND length(json_extract(a.admission_json,'$.workflowSource.definitionRevision'))>0
                 ORDER BY json_extract(s.header_json,'$.createdAt') DESC, s.session_id DESC LIMIT ?5"
            ).map_err(|e| StoreError::Backend(e.to_string()))?;
            let ids = statement.query_map(params![owner, exclude.as_str(), workflow.as_str(), origin, limit as i64], |row| row.get::<_, String>(0))
                .map_err(|e| StoreError::Backend(e.to_string()))?
                .collect::<Result<Vec<_>, _>>().map_err(|e| StoreError::Backend(e.to_string()))?;
            ids.into_iter().map(|id| {
                let id = SessionId::new(id).map_err(|_| StoreError::InvalidId)?;
                let (_, snapshot) = session::load_owned(tx, &id, owner)?.ok_or(StoreError::NotFound)?;
                if snapshot.workflow_id != *workflow || !snapshot.status.is_terminal() {
                    return Err(StoreError::InvalidHistory("workflow context history changed".into()));
                }
                Ok(snapshot)
            }).collect()
        })
    }
}
