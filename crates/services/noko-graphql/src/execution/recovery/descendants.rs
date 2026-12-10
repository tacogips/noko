//! Reads of callee sessions below the session being resumed.
use super::{super::route_witness::PROJECTION_ROUTE_IDENTITY, RecoveryStore, launch_overrides};
use noko_session::{
    INTERRUPTION_ACKNOWLEDGEMENT_KEY, MAX_CROSS_WORKFLOW_DEPTH, SessionId, SessionSnapshot,
    SessionStore, StoreError,
};
use serde_json::Value;

impl RecoveryStore<'_> {
    /// Read a child, or a deeper cross-workflow callee, with authenticated history.
    pub(super) fn load_descendant(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        let stored = SessionStore::load(self.store, id)?;
        // Walk up to the direct child, which the active wave of this claim names.
        let mut current = stored.clone();
        for _ in 0..MAX_CROSS_WORKFLOW_DEPTH {
            let parent = current
                .parent_session_id
                .as_ref()
                .ok_or(StoreError::InvocationConflict)?;
            if parent == self.id {
                break;
            }
            current = SessionStore::load(self.store, parent)?;
        }
        let direct = self.store.load_claimed_local_child(
            self.id,
            self.owner,
            self.generation,
            &current.session_id,
        )?;
        let child = if direct.session_id == *id {
            direct
        } else {
            let (_, owned) = self
                .store
                .try_load_owned_snapshot(id, self.owner)?
                .ok_or(StoreError::InvocationConflict)?;
            if owned.root_session_id != direct.root_session_id {
                return Err(StoreError::InvocationConflict);
            }
            owned
        };
        if !self.history_authenticated(&child)? {
            return Err(StoreError::InvocationConflict);
        }
        Ok(child)
    }

    fn history_authenticated(&self, child: &SessionSnapshot) -> Result<bool, StoreError> {
        if child.executions.is_empty() {
            return Ok(true);
        }
        let pins = child.metadata.get("externalPinChain");
        let primary = if pins.is_some() {
            Some(PROJECTION_ROUTE_IDENTITY)
        } else {
            self.child_route
        };
        // A cross-workflow callee, and its local branches, also record monitored
        // attempts under its pin.
        let callee = noko_session::records_callee_route(&child.metadata)
            .then(|| {
                pins.and_then(Value::as_array)
                    .and_then(|pins| pins.last())
                    .and_then(|pin| pin["definitionDigest"].as_str())
                    .map(noko_session::pinned_callee_route_identity)
                    .ok_or(StoreError::InvocationConflict)
            })
            .transpose()?;
        let matches = |execution: &noko_session::ExecutionId, identity: &str| {
            launch_overrides::route_history_matches(
                self.store,
                child,
                self.owner,
                &[(execution, identity)],
            )
        };
        // A local branch runs the caller's own nodes; a pinned callee does not.
        let node_route = |execution: &noko_session::StepExecution| {
            self.branch_routes
                .iter()
                .find(|(node, _)| pins.is_none() && node == &execution.node_id)
                .map(|(_, identity)| identity.as_str())
        };
        for execution in &child.executions {
            let id = &execution.execution_id;
            // An acknowledged interruption publishes nothing and is not reused;
            // it may have stopped before its route was recorded.
            if execution
                .metadata
                .get(INTERRUPTION_ACKNOWLEDGEMENT_KEY)
                .is_some()
            {
                continue;
            }
            let mut authenticated = false;
            for identity in [primary, node_route(execution), callee.as_deref()]
                .into_iter()
                .flatten()
            {
                if matches(id, identity)? {
                    authenticated = true;
                    break;
                }
            }
            if !authenticated {
                return Ok(false);
            }
        }
        Ok(true)
    }
}
