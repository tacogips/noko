//! Storage roots that one `gc` invocation processes.
use super::Composition;
use noko_retention::{
    artifacts::{project_store_roots, user_store_roots},
    report::TargetKind,
};
use std::path::{Path, PathBuf};

/// One user, project, or explicitly named storage root.
pub(super) struct Target {
    pub(super) kind: TargetKind,
    pub(super) root: PathBuf,
    pub(super) session_store: PathBuf,
    pub(super) artifact_root: PathBuf,
    pub(super) memory_root: PathBuf,
    pub(super) logs: Option<PathBuf>,
    /// Root holding generated history and event receipts.
    pub(super) generated: Option<PathBuf>,
    /// `artifact_root` belongs to `session_store`, so retention may remove the
    /// session directories under it.
    pub(super) artifacts_bound: bool,
}

fn canonical(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_owned())
}

/// Which stores the command line selects.
#[derive(Debug, Clone, Copy)]
pub(super) enum Selection<'a> {
    User,
    Project,
    /// `--scope all` or no option, with the store named by `--session-store`.
    All(Option<&'a str>),
    /// `--session-store` without `--scope`: that store and nothing else.
    Store(&'a str),
}

fn user_target(ctx: &Composition, home: &Path) -> Option<Target> {
    let root = home.join(".noko");
    let owned = user_store_roots(&ctx.app_root);
    (root.exists() || ctx.app_root.exists()).then(|| Target {
        kind: TargetKind::User,
        root,
        session_store: owned.session_store,
        artifact_root: owned.artifact_root,
        memory_root: owned.memory_root,
        logs: Some(ctx.app_root.join("logs")),
        generated: Some(ctx.app_root.clone()),
        artifacts_bound: true,
    })
}

fn project_target(home: &Path, project: &Path) -> Option<Target> {
    let root = project.join(".noko");
    let owned = project_store_roots(home, project)?;
    root.exists().then(|| Target {
        kind: TargetKind::Project,
        session_store: owned.session_store,
        artifact_root: owned.artifact_root,
        memory_root: owned.memory_root,
        logs: Some(root.join("logs")),
        generated: Some(root.clone()),
        artifacts_bound: true,
        root,
    })
}

fn explicit_target(ctx: &Composition, store: PathBuf) -> Target {
    Target {
        kind: TargetKind::Explicit,
        root: store.clone(),
        session_store: store,
        // The application artifact and memory roots are shared by every store
        // that does not choose its own, so ownership there is unknown.
        artifact_root: ctx.app_root.join("artifacts"),
        memory_root: ctx.app_root.join("memory"),
        logs: None,
        generated: None,
        artifacts_bound: false,
    }
}

fn exists(path: &Path) -> Result<bool, String> {
    path.try_exists().map_err(super::super::runtime_error)
}

/// The single target of `--session-store` without `--scope`. A user or project
/// store keeps its own policy and artifact root; logs and generated history are
/// not part of the named store and are left alone.
fn store_only(
    ctx: &Composition,
    home: &Path,
    project: &Path,
    raw: &str,
) -> Result<Option<Target>, String> {
    let store = project.join(raw);
    if !exists(&store)? {
        return Ok(None);
    }
    let store = canonical(&store);
    let owner = [user_target(ctx, home), project_target(home, project)]
        .into_iter()
        .flatten()
        .find(|target| canonical(&target.session_store) == store);
    Ok(Some(match owner {
        Some(target) => Target {
            logs: None,
            generated: None,
            ..target
        },
        None => explicit_target(ctx, store),
    }))
}

/// Resolve the stores to process. `user` and `project` are used when their roots
/// exist. Unlike Riela, `--session-store` selects only the named store unless
/// `--scope all` is given (D-P11-GC-ACCEPT).
pub(super) fn resolve(
    ctx: &Composition,
    home: &Path,
    project: &Path,
    selection: Selection<'_>,
) -> Result<Vec<Target>, String> {
    let (user, local, explicit) = match selection {
        Selection::Store(raw) => {
            return Ok(store_only(ctx, home, project, raw)?.into_iter().collect());
        }
        Selection::User => (true, false, None),
        Selection::Project => (false, true, None),
        Selection::All(raw) => (true, true, raw),
    };
    let mut targets = Vec::new();
    if user {
        targets.extend(user_target(ctx, home));
    }
    if local {
        targets.extend(project_target(home, project));
    }
    if let Some(raw) = explicit.filter(|raw| !raw.is_empty()) {
        let store = project.join(raw);
        let covered = targets
            .iter()
            .any(|target| canonical(&target.session_store) == canonical(&store));
        if !covered && exists(&store)? {
            targets.push(explicit_target(ctx, canonical(&store)));
        }
    }
    Ok(targets)
}
