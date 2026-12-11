//! Local-owner GraphQL session views and their CLI rendering.
use crate::{
    cli::exit::ExitStatus,
    composition::{Composition, session_store::LocalSessionStore},
};
use noko_graphql::session_views::{
    SessionViewAction, SessionViewError, SessionViewProvider, SessionViewSource, ViewScope,
};
use noko_session::{SessionId, SessionSnapshot, SessionStore, SnapshotLoader, StoreError};
use std::{path::Path, sync::Arc};

pub(super) async fn run(action: &str, args: &[String], ctx: &Composition) -> ExitStatus {
    let mut iter = args.iter();
    let mut id = None;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--session-store" | "--output" => {
                iter.next();
            }
            "--include-children" => {}
            _ => id = Some(arg),
        }
    }
    let Some(id) = id else {
        eprintln!("missing session id");
        return ExitStatus::Failure;
    };
    let store = match LocalSessionStore::open(option(args, "--session-store").map(Path::new), ctx) {
        Ok(store) => store,
        Err(error) => {
            eprintln!("{error}");
            return ExitStatus::Failure;
        }
    };
    let (field, query) = match action {
        "session-health" => (
            "sessionHealth",
            "query($id: String!) { sessionHealth(sessionId: $id) }",
        ),
        "session-progress" => (
            "sessionProgress",
            "query($id: String!, $children: Boolean!) { sessionProgress(sessionId: $id, includeChildren: $children) }",
        ),
        _ => (
            "workflowSession",
            "query($id: String!) { workflowSession(sessionId: $id) }",
        ),
    };
    let variables = serde_json::json!({"id": id, "children": args.iter().any(|arg| arg == "--include-children")});
    let provider = SessionViewProvider(Arc::new(LocalViews(store.store.clone())));
    let response = match super::schema::execute(ctx, &store, query, variables, Some(provider)).await
    {
        Ok(response) => response,
        Err(error) => {
            eprintln!("{error}");
            return ExitStatus::Failure;
        }
    };
    let value = match serde_json::to_value(&response) {
        Ok(value) => value,
        Err(error) => {
            eprintln!("{error}");
            return ExitStatus::Failure;
        }
    };
    if !response.errors.is_empty() {
        println!("{value}");
        return ExitStatus::Failure;
    }
    let value = &value["data"][field];
    if option(args, "--output") == Some("text") {
        if let Some(fields) = value.as_object() {
            for (key, value) in fields {
                println!("{key}: {value}");
            }
        } else {
            println!("{value}");
        }
    } else {
        println!("{value}");
    }
    ExitStatus::Success
}

fn option<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
    args.windows(2)
        .find(|pair| pair[0] == name)
        .map(|pair| pair[1].as_str())
}

pub(super) struct LocalViews(pub(super) Arc<noko_store_sqlite::SqliteStore>);
impl SessionViewSource for LocalViews {
    fn view(
        &self,
        scope: &ViewScope,
        action: SessionViewAction,
        id: &str,
        include_children: bool,
    ) -> Result<serde_json::Value, SessionViewError> {
        let id = SessionId::new(id.to_owned()).map_err(|e| error("INVALID_SESSION_ID", e))?;
        let loader = ScopedLoader {
            store: &self.0,
            scope,
        };
        let snapshot = loader.load_snapshot(&id).map_err(|e| {
            let code = if matches!(e, StoreError::NotFound) {
                "SESSION_NOT_FOUND"
            } else {
                "SESSION_STORE_ERROR"
            };
            error(code, e)
        })?;
        match action {
            SessionViewAction::SessionProgress => {
                let mut progress = serde_json::to_value(noko_observe::summarize_snapshot(
                    &snapshot,
                    chrono::Utc::now(),
                ))
                .map_err(|e| error("SESSION_STORE_ERROR", e))?;
                if include_children {
                    let rollup = noko_observe::rollup(&loader, &id, true, 1000, chrono::Utc::now())
                        .map_err(|e| error("SESSION_STORE_ERROR", e))?;
                    progress["children"] = serde_json::to_value(rollup.root.children)
                        .map_err(|e| error("SESSION_STORE_ERROR", e))?;
                    progress["truncated"] = serde_json::json!(rollup.truncated);
                }
                Ok(progress)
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
            SessionViewAction::WorkflowSession => {
                serde_json::to_value(snapshot).map_err(|e| error("SESSION_STORE_ERROR", e))
            }
        }
    }
}

fn error(code: &str, error: impl std::fmt::Display) -> SessionViewError {
    SessionViewError {
        code: code.into(),
        message: error.to_string(),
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
