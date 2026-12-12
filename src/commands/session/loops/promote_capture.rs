//! Load workflow definitions for `loop promote` strictly from SQLite.
use crate::composition::{
    Composition, execution::resolve::resolve_db_workflow, session_store::LocalSessionStore,
};
use noko_store_sqlite::workflows::PackageScope;

pub(super) fn definition_json(
    store: &LocalSessionStore,
    ctx: &Composition,
    workflow_id: &str,
    scope: Option<PackageScope>,
) -> Result<String, String> {
    let snapshot =
        resolve_db_workflow(ctx, store, workflow_id, scope, false).map_err(|e| e.to_string())?;
    Ok(snapshot.record.definition_json)
}
