//! Conservative collection under the current application roots.
use super::{Command, Composition};
use noko_fsafe::{FileKind, Root};
use noko_retention::gc::{collect_aged, descendants_are_older};
use std::path::Path;

pub(super) fn run(command: &Command, ctx: &Composition) -> Result<(), String> {
    if !command.positional.is_empty() || command.value("session-store").is_some() {
        return Err("custom session stores are not supported by garbage collection".into());
    }
    for key in [
        "results-max-age-days",
        "results-max-total-bytes",
        "messages-max-age-days",
        "messages-max-total-bytes",
        "logs-max-age-days",
        "logs-max-total-bytes",
    ] {
        if command.value(key).is_some() {
            return Err(format!("--{key} is not supported by garbage collection"));
        }
    }
    if command
        .value("output")
        .is_some_and(|v| !matches!(v, "text" | "json"))
    {
        return Err("output must be text or json".into());
    }
    let scope = command.value("scope").unwrap_or("user");
    if !matches!(scope, "user" | "project" | "all") {
        return Err("scope must be user, project, or all".into());
    }
    let days: u64 = 30;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(super::runtime_error)?
        .as_nanos();
    let cutoff = i128::try_from(now)
        .map_err(super::runtime_error)?
        .saturating_sub(i128::from(days).saturating_mul(86_400_000_000_000));
    // Canonicalize the trusted composition roots, then open every component of
    // the .noko root without following symlinks. This supports platforms where
    // system temporary-directory prefixes are themselves symlinks.
    let home = ctx.home.canonicalize().map_err(super::runtime_error)?;
    let cwd = ctx.cwd.canonicalize().map_err(super::runtime_error)?;
    let project = match command.value("working-dir") {
        Some(path) => std::path::PathBuf::from(path)
            .canonicalize()
            .map_err(super::runtime_error)?,
        None => cwd.clone(),
    };
    if !project.starts_with(&cwd) {
        return Err("working directory must be within the current project".into());
    }
    let mut removed = Vec::new();
    let mut would_delete = Vec::new();
    let mut skipped = Vec::new();
    if matches!(scope, "user" | "all") {
        collect(
            &ctx.app_root,
            cutoff,
            command.options.contains_key("dry-run"),
            &mut removed,
            &mut would_delete,
            &mut skipped,
        )?;
    }
    if matches!(scope, "project" | "all") && project != home {
        collect(
            &project.join(".noko"),
            cutoff,
            command.options.contains_key("dry-run"),
            &mut removed,
            &mut would_delete,
            &mut skipped,
        )?;
    }
    let report = serde_json::json!({"dry_run":command.options.contains_key("dry-run"), "removed":removed, "would_delete":would_delete, "skipped":skipped});
    println!("{report}");
    Ok(())
}
fn collect(
    path: &Path,
    cutoff: i128,
    dry: bool,
    removed: &mut Vec<String>,
    would_delete: &mut Vec<String>,
    skipped: &mut Vec<String>,
) -> Result<(), String> {
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(super::runtime_error(e)),
        Ok(m) if !m.is_dir() || m.file_type().is_symlink() => {
            return Err(super::runtime_error(
                "garbage collection root is not a directory",
            ));
        }
        Ok(_) => {}
    }
    let root = Root::open(path, true, None).map_err(super::runtime_error)?;
    if dry {
        // Preview only candidates whose complete descendants are safe to inspect.
        preview(&root, "events/receipts", cutoff, would_delete);
        preview_history(&root, "workflow-history", cutoff, would_delete);
    } else {
        let report = collect_aged(&root, cutoff);
        removed.extend(report.removed);
        skipped.extend(report.skipped);
    }
    Ok(())
}
fn preview(root: &Root, path: &str, cutoff: i128, output: &mut Vec<String>) {
    if !root
        .stat_at(path)
        .is_ok_and(|stat| stat.info.kind == FileKind::Directory)
    {
        return;
    }
    if let Ok(names) = root.names_at(path) {
        for name in names {
            let child = format!("{path}/{name}");
            if descendants_are_older(root, &child, cutoff) {
                output.push(child);
            }
        }
    }
}

fn preview_history(root: &Root, path: &str, cutoff: i128, output: &mut Vec<String>) {
    if !root
        .stat_at(path)
        .is_ok_and(|stat| stat.info.kind == FileKind::Directory)
    {
        return;
    }
    if let Ok(names) = root.names_at(path) {
        for name in names {
            let child = format!("{path}/{name}");
            if name == "snapshots" {
                preview(root, &child, cutoff, output);
            } else {
                preview_history(root, &child, cutoff, output);
            }
        }
    }
}
