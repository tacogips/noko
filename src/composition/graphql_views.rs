//! Store-backed projections shared by the HTTP GraphQL surface.
#[path = "graphql_views/instances.rs"]
mod instances;
#[path = "graphql_views/loops.rs"]
mod loops;
#[path = "graphql_views/sessions.rs"]
mod sessions;

use crate::composition::{Composition, session_store::LocalSessionStore};
use noko_graphql::{
    instance_views::InstanceViewSource,
    loop_views::LoopViewSource,
    session_views::{SessionListSource, SessionViewSource},
};
use std::sync::Arc;

pub(crate) struct Views {
    pub loops: Arc<dyn LoopViewSource>,
    pub sessions: Arc<dyn SessionListSource>,
    pub session: Arc<dyn SessionViewSource>,
    pub instances: Arc<dyn InstanceViewSource>,
}

pub(crate) fn views(ctx: &Composition, store: &LocalSessionStore, profile: &str) -> Views {
    let sessions = Arc::new(sessions::Sessions {
        store: store.store.clone(),
    });
    Views {
        loops: Arc::new(loops::Loops {
            store: store.store.clone(),
            cwd: ctx.cwd.clone(),
            app_root: ctx.app_root.clone(),
        }),
        sessions: sessions.clone(),
        session: sessions,
        instances: Arc::new(instances::Instances {
            ctx: ctx.clone(),
            store: LocalSessionStore {
                store: store.store.clone(),
                locks: store.locks.clone(),
                database_path: store.database_path.clone(),
            },
            home: ctx.home.clone(),
            cwd: ctx.cwd.clone(),
            profile_root: (profile != "default")
                .then(|| crate::composition::instances::profile::root(&ctx.app_root, profile)),
        }),
    }
}

fn err(error: impl std::fmt::Display) -> noko_graphql::session_views::SessionViewError {
    noko_graphql::session_views::SessionViewError {
        code: "VIEW_ERROR".into(),
        message: error.to_string(),
    }
}
fn string<'a>(input: &'a serde_json::Value, key: &str) -> Option<&'a str> {
    input.get(key).and_then(serde_json::Value::as_str)
}
fn required<'a>(input: &'a serde_json::Value, key: &str) -> Result<&'a str, String> {
    string(input, key)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("missing {key}"))
}

#[cfg(test)]
#[path = "graphql_views/tests.rs"]
mod tests;
