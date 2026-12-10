//! Conservative collection under the current application roots.
mod adapter;
mod runtime;
mod targets;

use super::{Command, Composition};
use noko_fsafe::{FileKind, Root};
use noko_retention::{
    config::load_effective_policy,
    gc::{collect_aged, descendants_are_older, tree_bytes},
    report::{GeneratedReport, TargetKind, TargetReport},
};
use runtime::{Policy, StoreRun, Totals};
use std::path::Path;
use targets::{Selection, Target};

pub(super) fn run(command: &Command, ctx: &Composition) -> Result<(), String> {
    if !command.positional.is_empty() {
        return Err("unexpected positional arguments".into());
    }
    if command
        .value("output")
        .is_some_and(|v| !matches!(v, "text" | "json"))
    {
        return Err("output must be text or json".into());
    }
    let session_store = command.value("session-store");
    let selection = match (command.value("scope"), session_store) {
        // Naming a store without a scope must never reach another store, so an
        // empty value (such as an unset shell variable) is an error.
        (None, Some("")) => return Err("--session-store must not be empty".into()),
        (None, Some(store)) => Selection::Store(store),
        // A narrower scope would silently prune another store than the named one.
        (Some("user" | "project"), Some(_)) => {
            return Err(
                "--session-store cannot be combined with --scope user or --scope project: \
                 remove --scope to process only that store, or use --scope all to process \
                 the user and project stores as well"
                    .into(),
            );
        }
        (scope, store) => match scope.unwrap_or("all") {
            "user" => Selection::User,
            "project" => Selection::Project,
            "all" => Selection::All(store),
            _ => return Err("scope must be user, project, or all".into()),
        },
    };
    runtime::validate_options(command)?;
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
    let dry = command.options.contains_key("dry-run");
    let targets = targets::resolve(ctx, &home, &project, selection)?;
    // As in Riela, a malformed configuration fails every scope before any
    // deletion. This parses only: no override is applied and no result is used.
    load_effective_policy(&ctx.home, &project, &ctx.env).map_err(|e| e.to_string())?;
    // Resolve every policy before the first deletion so that a configuration or
    // override error leaves all targets untouched. Only settings that apply to a
    // resolved target are loaded: user and explicit targets ignore project
    // settings.
    let work = targets
        .iter()
        .map(|target| {
            let directory = match target.kind {
                TargetKind::Project => &project,
                TargetKind::User | TargetKind::Explicit => &ctx.home,
            };
            Policy::load(command, ctx, directory).map(|policy| (target, policy))
        })
        .collect::<Result<Vec<_>, String>>()?;
    // The top-level fields describe the project target's policy when there is
    // one, and otherwise the first target's.
    let applied = work
        .iter()
        .find(|(target, _)| target.kind == TargetKind::Project)
        .or_else(|| work.first())
        .map(|(_, policy)| policy);
    let unused = match applied {
        Some(_) => None,
        None => {
            // As above, user and explicit selections ignore project settings.
            let directory = match selection {
                Selection::User | Selection::Store(_) => &ctx.home,
                Selection::Project | Selection::All(_) => &project,
            };
            Some(Policy::load_without_target(command, ctx, directory)?)
        }
    };
    let mut lists = Lists::default();
    let mut totals = Totals::default();
    let mut reports = Vec::new();
    let mut failures = Vec::new();
    for (target, policy) in &work {
        let report = run_target(target, policy, cutoff, dry, &mut lists, &mut totals);
        failures.extend(report.warnings.iter().cloned());
        reports.push(report);
    }
    let summary = applied
        .or(unused.as_ref())
        .ok_or("runtime: no retention policy was resolved")?;
    let (results, messages, logs) = totals.values(summary);
    let report = serde_json::json!({"dry_run":dry, "removed":lists.removed, "would_delete":lists.would_delete, "skipped":lists.skipped, "results":results, "messages":messages, "logs":logs, "dryRun":dry, "trigger":"manual", "targets":reports});
    if command.value("output") == Some("text") {
        print!("{}", text_summary(&report));
    } else {
        println!("{report}");
    }
    if failures.is_empty() {
        Ok(())
    } else {
        Err(super::runtime_error(failures.join("; ")))
    }
}

/// Relative paths of generated entries across all targets.
#[derive(Default)]
struct Lists {
    removed: Vec<String>,
    would_delete: Vec<String>,
    skipped: Vec<String>,
}

/// Run every retention step for one target; a failed step does not stop the others.
fn run_target(
    target: &Target,
    policy: &Policy,
    cutoff: i128,
    dry: bool,
    lists: &mut Lists,
    totals: &mut Totals,
) -> TargetReport {
    let mut warnings = Vec::new();
    let store = runtime::run_store(target, policy, dry).unwrap_or_else(|error| {
        warnings.push(error);
        StoreRun::default()
    });
    totals.add_store(&store);
    let (results, messages) = runtime::categories(&store, policy, dry);
    let logs = runtime::run_logs(target.logs.as_deref(), policy, dry).unwrap_or_else(|error| {
        warnings.push(error);
        runtime::logs_report(policy)
    });
    totals.add_logs(&logs);
    let generated = match &target.generated {
        Some(root) => collect(root, cutoff, dry, lists).unwrap_or_else(|error| {
            warnings.push(error);
            GeneratedReport::default()
        }),
        None => GeneratedReport::default(),
    };
    TargetReport {
        kind: target.kind,
        root: target.root.display().to_string(),
        status: if warnings.is_empty() {
            "completed"
        } else {
            "failed"
        }
        .into(),
        results,
        messages,
        logs,
        generated,
        orphan_locks: store.orphan_locks,
        reclamation: store.reclamation,
        skipped_artifacts: store.skipped_artifacts,
        warnings,
    }
}

fn collect(
    path: &Path,
    cutoff: i128,
    dry: bool,
    lists: &mut Lists,
) -> Result<GeneratedReport, String> {
    let mut generated = GeneratedReport::default();
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(generated),
        Err(e) => return Err(e.to_string()),
        Ok(m) if !m.is_dir() || m.file_type().is_symlink() => {
            return Err("garbage collection root is not a directory".into());
        }
        Ok(_) => {}
    }
    let root = Root::open(path, true, None).map_err(|e| e.to_string())?;
    if dry {
        // Preview only candidates whose complete descendants are safe to inspect.
        let first = lists.would_delete.len();
        preview(&root, "events/receipts", cutoff, &mut lists.would_delete);
        preview_history(&root, "workflow-history", cutoff, &mut lists.would_delete);
        for path in &lists.would_delete[first..] {
            generated.removed_entry_count += 1;
            generated.removed_bytes += tree_bytes(&root, path);
        }
    } else {
        let report = collect_aged(&root, cutoff);
        generated.removed_entry_count = report.removed.len() as u64;
        generated.removed_bytes = report.removed_bytes;
        lists.removed.extend(report.removed);
        lists.skipped.extend(report.skipped);
    }
    Ok(generated)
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

/// Human-readable summary of the gc report (`--output text`).
fn text_summary(report: &serde_json::Value) -> String {
    let count = |key: &str| report[key].as_array().map_or(0, Vec::len);
    let dry = report["dryRun"].as_bool().unwrap_or(false);
    let mut out = format!(
        "gc {}\n  removed: {}\n  would delete: {}\n  skipped: {}\n",
        if dry { "(dry run)" } else { "complete" },
        count("removed"),
        count("would_delete"),
        count("skipped"),
    );
    for key in ["results", "messages", "logs"] {
        let fields: &[&str] = if key == "logs" {
            &[
                "state",
                "selected",
                "removed",
                "beforeBytes",
                "remainingBytes",
                "capAchieved",
            ]
        } else {
            &[
                "state",
                "selectedFamilies",
                "deletedFamilies",
                "protectedFamilies",
                "beforeBytes",
                "remainingBytes",
                "capAchieved",
                "pendingCleanup",
                "executionLocked",
            ]
        };
        out.push_str(&format!("  {key}:"));
        for field in fields {
            let value = &report[key][field];
            if value.is_null()
                || (matches!(*field, "pendingCleanup" | "executionLocked")
                    && (value.as_u64() == Some(0) || value.as_bool() == Some(false)))
            {
                continue;
            }
            let text = value
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| value.to_string());
            out.push_str(&format!(" {field}={text}"));
        }
        out.push('\n');
    }
    for target in report["targets"].as_array().into_iter().flatten() {
        if let Some(root) = target["root"].as_str() {
            out.push_str(&format!("  target: {root}\n"));
        }
    }
    out
}
