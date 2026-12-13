//! Task-aware handover directory cleanup.
use noko_sqlitex::turso::params;
use std::path::PathBuf;

use noko_fsafe::{FileKind, Root};
use noko_sqlitex::turso::OptionalExtension;
use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions};
use tokio_util::sync::CancellationToken;

/// Results from a handover scan. Database uncertainty protects all handovers.
#[derive(Debug, Default)]
pub struct HandoverReport {
    pub removed: Vec<String>,
    pub skipped: Vec<String>,
    pub database_unavailable: bool,
}

/// Scan a pinned store, using all existing task databases in the same scope.
/// An empty list, unavailable database, or missing task table prevents deletion.
pub fn collect_handovers(root: &Root, database_paths: &[PathBuf]) -> HandoverReport {
    let mut report = HandoverReport::default();
    let Some(databases) = open_databases(database_paths) else {
        report.database_unavailable = true;
        return report;
    };
    for base in ["sessions/handovers", "sessions/runtime-records/handovers"] {
        let Ok(stat) = root.stat_at(base) else {
            continue;
        };
        if stat.info.kind != FileKind::Directory {
            report.skipped.push(base.to_owned());
            continue;
        }
        let Ok(names) = root.names_at(base) else {
            report.skipped.push(base.to_owned());
            continue;
        };
        for task in names {
            let path = format!("{base}/{task}");
            let removable = root
                .stat_at(&path)
                .is_ok_and(|s| s.info.kind == FileKind::Directory)
                && databases
                    .iter()
                    .all(|db| task_is_terminal_or_absent(db, &task));
            if removable && root.remove_sealed_tree(&path).is_ok() {
                report.removed.push(path);
            } else {
                report.skipped.push(path);
            }
        }
    }
    report
}

pub(crate) fn open_databases(database_paths: &[PathBuf]) -> Option<Vec<Database>> {
    if database_paths.is_empty() {
        return None;
    }
    let mut databases = Vec::new();
    for path in database_paths {
        let Ok(db) = Database::open(
            path,
            OpenMode::StrictReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new(),
        ) else {
            return None;
        };
        let valid = db
            .connection()
            .prepare("SELECT id, state FROM work_tasks LIMIT 0")
            .is_ok();
        if !valid {
            return None;
        }
        databases.push(db);
    }
    Some(databases)
}

pub(crate) fn task_is_terminal_or_absent(db: &Database, task: &str) -> bool {
    let state: Result<Option<String>, noko_sqlitex::turso::SqlitexError> = db
        .connection()
        .query_row(
            "SELECT state FROM work_tasks WHERE id=?1",
            params![task],
            |row| row.get(0),
        )
        .optional();
    match state {
        Ok(None) => true,
        Ok(Some(state)) => matches!(
            state.as_str(),
            "succeeded" | "failed" | "cancelled" | "superseded"
        ),
        Err(_) => false,
    }
}
