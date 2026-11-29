//! Local handover ref cleanup using a bounded argv-only process runner.
use std::path::{Path, PathBuf};

use noko_clock::Clock;
use noko_procrun::{CommandSpec, ProcessRunner};
use tokio_util::sync::CancellationToken;

use crate::gc_handover::{open_databases, task_is_terminal_or_absent};

/// Result of attempting local handover ref cleanup.
#[derive(Debug, Default)]
pub struct RefReport {
    pub removed: Vec<String>,
    pub skipped: Vec<String>,
    pub unavailable: bool,
}

/// Remove only refs whose task is terminal or absent in every supplied database.
pub async fn collect_refs(
    project: &Path,
    git: &Path,
    databases: &[PathBuf],
    runner: &dyn ProcessRunner,
    clock: &dyn Clock,
    cancel: CancellationToken,
) -> RefReport {
    let mut report = RefReport::default();
    let Some(databases) = open_databases(databases) else {
        report.unavailable = true;
        return report;
    };
    let mut list = command(project, git, clock);
    list.args = vec![
        "for-each-ref".into(),
        "--format=%(refname)%00%(objectname)".into(),
        "refs/noko/handovers/".into(),
        "refs/riela/handovers/".into(),
    ];
    let Ok(result) = runner.run(list, cancel.clone()).await else {
        report.unavailable = true;
        return report;
    };
    if result.exit_code != 0 || result.signaled || result.truncated || result.stdout_invalid_utf8 {
        report.unavailable = true;
        return report;
    }
    let Ok(output) = std::str::from_utf8(&result.stdout) else {
        report.unavailable = true;
        return report;
    };
    for line in output.lines() {
        let Some((name, oid)) = line.split_once('\0') else {
            report.skipped.push(line.to_owned());
            continue;
        };
        let Some(task) = task_in_ref(name) else {
            report.skipped.push(name.to_owned());
            continue;
        };
        if !matches!(oid.len(), 40 | 64)
            || !oid.bytes().all(|b| b.is_ascii_hexdigit())
            || !databases
                .iter()
                .all(|db| task_is_terminal_or_absent(db, task))
        {
            report.skipped.push(name.to_owned());
            continue;
        }
        let mut delete = command(project, git, clock);
        delete.args = vec!["update-ref".into(), "-d".into(), name.into(), oid.into()];
        match runner.run(delete, cancel.clone()).await {
            Ok(out) if out.exit_code == 0 && !out.signaled && !out.truncated => {
                report.removed.push(name.to_owned())
            }
            _ => report.skipped.push(name.to_owned()),
        }
    }
    report
}

fn command(project: &Path, git: &Path, clock: &dyn Clock) -> CommandSpec {
    let mut spec = CommandSpec::new(git);
    spec.dir = Some(project.to_path_buf());
    spec.inherit_env = false;
    spec.deadline = Some(clock.now() + chrono::Duration::seconds(10));
    spec.stdout_limit = Some(1024 * 1024);
    spec.stderr_limit = Some(64 * 1024);
    spec
}

fn task_in_ref(name: &str) -> Option<&str> {
    let suffix = name
        .strip_prefix("refs/noko/handovers/")
        .or_else(|| name.strip_prefix("refs/riela/handovers/"))?;
    let (task, handover) = suffix.split_once('/')?;
    if task.is_empty() || handover.is_empty() || handover.contains('/') {
        return None;
    }
    Some(task)
}
