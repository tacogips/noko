//! Storage roots that one `gc` invocation processes.
use super::Composition;
use noko_retention::{
    artifacts::{project_store_roots, user_store_roots},
    report::TargetKind,
};
use std::path::{Path, PathBuf};

const DATABASE: &str = "runtime-message-log.sqlite";

/// One user or project storage root.
pub(super) struct Target {
    pub(super) kind: TargetKind,
    pub(super) root: PathBuf,
    pub(super) database: PathBuf,
    pub(super) artifact_root: PathBuf,
    pub(super) memory_root: PathBuf,
    pub(super) logs: Option<PathBuf>,
    /// Root holding generated history and event receipts.
    pub(super) generated: Option<PathBuf>,
    /// `artifact_root` belongs to the store, so retention may remove the
    /// session directories under it.
    pub(super) artifacts_bound: bool,
}

/// Which stores the command line selects.
#[derive(Debug, Clone, Copy)]
pub(super) enum Selection {
    User,
    Project,
    All,
}

fn user_target(ctx: &Composition, home: &Path) -> Result<Option<Target>, String> {
    let runtime = ctx.runtime_config().map_err(|e| e.to_string())?;
    let root = home.join(".noko");
    let database = runtime.paths.database.clone();
    let artifact_root = runtime.paths.artifact_root.clone();
    let owned = user_store_roots(&ctx.app_root);
    Ok(
        (root.exists() || ctx.app_root.exists() || database.exists()).then(|| Target {
            kind: TargetKind::User,
            root,
            database,
            artifact_root,
            memory_root: owned.memory_root,
            logs: Some(ctx.app_root.join("logs")),
            generated: Some(ctx.app_root.clone()),
            artifacts_bound: true,
        }),
    )
}

fn project_target(home: &Path, project: &Path) -> Option<Target> {
    let root = project.join(".noko");
    let owned = project_store_roots(home, project)?;
    root.exists().then(|| Target {
        kind: TargetKind::Project,
        database: owned.session_store.join(DATABASE),
        artifact_root: owned.artifact_root,
        memory_root: owned.memory_root,
        logs: Some(root.join("logs")),
        generated: Some(root.clone()),
        artifacts_bound: true,
        root,
    })
}

/// Resolve the stores to process (`user` uses the configured database and artifact root
/// from `config.toml`; `project` is included when its `.noko` root exists).
pub(super) fn resolve(
    ctx: &Composition,
    home: &Path,
    project: &Path,
    selection: Selection,
) -> Result<Vec<Target>, String> {
    let (user, local) = match selection {
        Selection::User => (true, false),
        Selection::Project => (false, true),
        Selection::All => (true, true),
    };
    let mut targets = Vec::new();
    if user {
        targets.extend(user_target(ctx, home)?);
    }
    if local {
        targets.extend(project_target(home, project));
    }
    Ok(targets)
}
