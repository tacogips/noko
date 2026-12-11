//! Conservative age checks for garbage-collection candidates.
use noko_fsafe::{FileKind, Root};

/// Deepest directory nesting that is traversed; anything beyond it is retained.
pub const MAX_DIRECTORY_DEPTH: usize = 128;

/// Return false whenever a descendant cannot be safely inspected or is not old enough.
/// Symlinks and special files are never followed or considered removable.
/// Trees nested deeper than [`MAX_DIRECTORY_DEPTH`] are not removable.
pub fn descendants_are_older(root: &Root, relative_path: &str, cutoff_ns: i128) -> bool {
    older_within(root, relative_path, cutoff_ns, 0)
}

fn older_within(root: &Root, relative_path: &str, cutoff_ns: i128, depth: usize) -> bool {
    let Ok(stat) = root.stat_at(relative_path) else {
        return false;
    };
    if stat.mtime_ns >= cutoff_ns {
        return false;
    }
    match stat.info.kind {
        FileKind::Regular => true,
        FileKind::Directory => {
            if depth >= MAX_DIRECTORY_DEPTH || stat.info.mode & 0o444 == 0 {
                return false;
            }
            let Ok(names) = root.names_at(relative_path) else {
                return false;
            };
            names.iter().all(|name| {
                let path = if relative_path.is_empty() {
                    name.clone()
                } else {
                    format!("{relative_path}/{name}")
                };
                older_within(root, &path, cutoff_ns, depth + 1)
            })
        }
        FileKind::Symlink | FileKind::Special => false,
    }
}

/// Total size of the regular files at or below a path, without following links.
pub fn tree_bytes(root: &Root, relative_path: &str) -> u64 {
    let Ok(stat) = root.stat_at(relative_path) else {
        return 0;
    };
    match stat.info.kind {
        FileKind::Regular => stat.info.size,
        FileKind::Directory => root.names_at(relative_path).map_or(0, |names| {
            names.iter().fold(0_u64, |total, name| {
                total.saturating_add(tree_bytes(root, &format!("{relative_path}/{name}")))
            })
        }),
        FileKind::Symlink | FileKind::Special => 0,
    }
}

/// Outcome of scanning aged history and receipt entries.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct AgedCollectionReport {
    pub removed: Vec<String>,
    pub skipped: Vec<String>,
    /// File bytes held by the removed entries.
    pub removed_bytes: u64,
    /// Session payload deletion is reserved for terminal retention.
    pub removed_session_count: usize,
}

/// Remove eligible aged history snapshots and receipts beneath a pinned store root.
pub fn collect_aged(root: &Root, cutoff_ns: i128) -> AgedCollectionReport {
    let mut report = AgedCollectionReport::default();
    scan_history(root, "workflow-history", cutoff_ns, 0, &mut report);
    collect_children(root, "events/receipts", cutoff_ns, &mut report);
    report
}

fn scan_history(
    root: &Root,
    path: &str,
    cutoff: i128,
    depth: usize,
    report: &mut AgedCollectionReport,
) {
    let Ok(stat) = root.stat_at(path) else { return };
    if stat.info.kind != FileKind::Directory || depth >= MAX_DIRECTORY_DEPTH {
        report.skipped.push(path.to_owned());
        return;
    }
    let Ok(names) = root.names_at(path) else {
        report.skipped.push(path.to_owned());
        return;
    };
    for name in names {
        let child = format!("{path}/{name}");
        if name == "snapshots" {
            collect_children(root, &child, cutoff, report);
        } else if root
            .stat_at(&child)
            .is_ok_and(|s| s.info.kind == FileKind::Directory)
        {
            scan_history(root, &child, cutoff, depth + 1, report);
        } else {
            report.skipped.push(child);
        }
    }
}

fn collect_children(root: &Root, path: &str, cutoff: i128, report: &mut AgedCollectionReport) {
    let Ok(stat) = root.stat_at(path) else { return };
    if stat.info.kind != FileKind::Directory {
        report.skipped.push(path.to_owned());
        return;
    }
    let Ok(names) = root.names_at(path) else {
        report.skipped.push(path.to_owned());
        return;
    };
    for name in names {
        let child = format!("{path}/{name}");
        let bytes = tree_bytes(root, &child);
        if descendants_are_older(root, &child, cutoff) && root.remove_sealed_tree(&child).is_ok() {
            report.removed_bytes = report.removed_bytes.saturating_add(bytes);
            report.removed.push(child);
        } else {
            report.skipped.push(child);
        }
    }
}
