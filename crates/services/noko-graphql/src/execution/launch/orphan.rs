//! Cancellation of a claimed run that no process is driving.
use super::*;

fn not_running() -> ExecutionRejection {
    reject("SESSION_NOT_RUNNING", "Session is not running")
}

impl SqliteExecutionProvider {
    /// A killed process leaves its run recorded as running. The exclusive
    /// execution lock proves that nothing drives it, so the whole run ends
    /// cancelled and every claim below it is fenced.
    pub(super) async fn cancel_orphaned(
        &self,
        principal: &ExecutionPrincipal,
        id: &SessionId,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let _lock = self
            .acquire_lock(id.as_str())
            .await
            .map_err(|_| not_running())?;
        let snapshot = self
            .store
            .cancel_orphaned_run(id, principal.id(), self.clock.now())
            .map_err(|_| not_running())?;
        self.factory.complete_session(id);
        Ok(SessionMutationPayload {
            result: ControlPlaneResult {
                accepted: true,
                status: "found".into(),
                diagnostics: vec![],
            },
            session_id: Some(id.as_str().into()),
            status: Some("cancelled".into()),
            lineage: Some(SessionLineage {
                session_id: snapshot.session_id.as_str().into(),
                parent_session_id: snapshot.parent_session_id.map(|id| id.as_str().into()),
                root_session_id: snapshot.root_session_id.as_str().into(),
                entry_mode: "resume".into(),
                source_step_id: snapshot.current_step_id.map(|id| id.as_str().into()),
            }),
        })
    }
}
