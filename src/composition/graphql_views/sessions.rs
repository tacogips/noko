use super::{err, string};
use noko_graphql::session_views::{
    SessionListSource, SessionViewAction, SessionViewError, SessionViewSource, ViewScope,
};
use noko_session::{SessionId, SessionSnapshot, SessionStore, SnapshotLoader, StoreError};
use noko_sqlitex::turso::params;
use serde_json::Value;
use std::sync::Arc;

pub(super) struct Sessions {
    pub store: Arc<noko_store_sqlite::SqliteStore>,
}

pub(super) fn snapshots(
    store: &noko_store_sqlite::SqliteStore,
    scope: &ViewScope,
) -> Result<Vec<SessionSnapshot>, String> {
    let ids = store
        .transaction(|tx| {
            let mut statement = tx
                .connection()
                .prepare("SELECT s.session_id FROM workflow_runtime_snapshots s LEFT JOIN workflow_execution_owners o ON o.session_id = s.session_id WHERE (?1 IS NULL OR o.owner = ?1)")
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            let rows = statement
                .query_map(params![(!scope.allow_all_owners).then_some(scope.owner.as_str())], |row| row.get::<_, String>(0))
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .map_err(|e| e.to_string())?;
    let loader = ScopedLoader { store, scope };
    ids.into_iter()
        .map(|id| {
            loader
                .load_snapshot(&SessionId::new(id).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())
        })
        .collect()
}
impl SessionListSource for Sessions {
    fn list(&self, scope: &ViewScope, input: Value) -> Result<Value, SessionViewError> {
        let mut sessions = snapshots(&self.store, scope).map_err(err)?;
        sessions.retain(|s| {
            string(&input, "workflow").is_none_or(|v| v == s.workflow_id.as_str())
                && string(&input, "status").is_none_or(|v| {
                    serde_json::to_value(s.status)
                        .ok()
                        .and_then(|x| x.as_str().map(str::to_owned))
                        .as_deref()
                        == Some(v)
                })
        });
        sessions.sort_by_key(|s| std::cmp::Reverse(s.created_at));
        sessions.truncate(input.get("limit").and_then(Value::as_u64).unwrap_or(10) as usize);
        serde_json::to_value(sessions).map_err(err)
    }
}
impl SessionViewSource for Sessions {
    fn view(
        &self,
        scope: &ViewScope,
        action: SessionViewAction,
        session_id: &str,
        include_children: bool,
    ) -> Result<Value, SessionViewError> {
        let id = SessionId::new(session_id.to_owned()).map_err(|e| SessionViewError {
            code: "INVALID_SESSION_ID".into(),
            message: e.to_string(),
        })?;
        let loader = ScopedLoader {
            store: &self.store,
            scope,
        };
        let snapshot = loader.load_snapshot(&id).map_err(|e| SessionViewError {
            code: if matches!(e, noko_session::StoreError::NotFound) {
                "SESSION_NOT_FOUND"
            } else {
                "SESSION_STORE_ERROR"
            }
            .into(),
            message: e.to_string(),
        })?;
        match action {
            SessionViewAction::WorkflowSession => serde_json::to_value(snapshot).map_err(err),
            SessionViewAction::SessionProgress => {
                let mut value = serde_json::to_value(noko_observe::summarize_snapshot(
                    &snapshot,
                    chrono::Utc::now(),
                ))
                .map_err(err)?;
                if include_children {
                    let rollup = noko_observe::rollup(&loader, &id, true, 1000, chrono::Utc::now())
                        .map_err(err)?;
                    value["children"] = serde_json::to_value(rollup.root.children).map_err(err)?;
                    value["truncated"] = serde_json::json!(rollup.truncated);
                }
                Ok(value)
            }
            SessionViewAction::SessionHealth => {
                let progress = noko_observe::summarize_snapshot(&snapshot, chrono::Utc::now());
                let activity = match progress.latest_backend_event_age_ms {
                    Some(age) if age <= 30_000 => "active",
                    Some(age) if age <= 180_000 => "quiet",
                    Some(_) => "stalled-suspect",
                    None => "unknown",
                };
                Ok(
                    serde_json::json!({"sessionId": snapshot.session_id, "backendActivity": activity, "progress": progress}),
                )
            }
        }
    }
}

struct ScopedLoader<'a> {
    store: &'a noko_store_sqlite::SqliteStore,
    scope: &'a ViewScope,
}
impl SnapshotLoader for ScopedLoader<'_> {
    fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        if self.scope.allow_all_owners {
            self.store.load(id)
        } else {
            self.store
                .load_owned_snapshot(id, &self.scope.owner)?
                .map(|(_, snapshot)| snapshot)
                .ok_or(StoreError::NotFound)
        }
    }
    fn list_child_snapshots(&self, id: &SessionId) -> Result<Vec<SessionSnapshot>, StoreError> {
        let children = self.store.list_child_snapshots(id)?;
        if self.scope.allow_all_owners {
            return Ok(children);
        }
        children
            .into_iter()
            .filter_map(|child| {
                match self
                    .store
                    .load_owned_snapshot(&child.session_id, &self.scope.owner)
                {
                    Ok(Some((_, snapshot))) => Some(Ok(snapshot)),
                    Ok(None) => None,
                    Err(error) => Some(Err(error)),
                }
            })
            .collect()
    }
}
