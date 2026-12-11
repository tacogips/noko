//! Typed paths, the one-time user lockfile migration and branch pin reports.
use super::PackageScope;
use noko_pkg::{install_plan::requirements, integrity::PackageInspection, lockfile::LockFile};
use std::path::{Component, Path, PathBuf};

/// Riela also refuses `..` in an in-package `--workflow-definition-dir`.
pub(super) const DEFINITION_DIR_ERROR: &str =
    "workflow definition directory must be relative to the package and must not contain '..'";

fn has_parent_component(path: &Path) -> bool {
    path.components()
        .any(|component| matches!(component, Component::ParentDir))
}

/// Join a user-typed path to `cwd`, accepting `..` as Riela does.
///
/// A path without `..` is only joined, so the checked readers keep refusing its
/// symlinks. Otherwise the prefix through the last `..` is resolved on disk and
/// the remaining components are appended unchanged. This is for typed arguments
/// only: paths inside a package manifest never accept `..`.
pub(super) fn typed_path(cwd: &Path, typed: impl AsRef<Path>) -> Result<PathBuf, String> {
    let joined = cwd.join(typed);
    let components: Vec<_> = joined.components().collect();
    let Some(last) = components
        .iter()
        .rposition(|component| matches!(component, Component::ParentDir))
    else {
        return Ok(joined);
    };
    let prefix: PathBuf = components[..=last].iter().collect();
    let mut resolved = prefix
        .canonicalize()
        .map_err(|error| format!("cannot resolve '..' in path {}: {error}", joined.display()))?;
    resolved.extend(&components[last + 1..]);
    Ok(resolved)
}

/// [`typed_path`] for an option which is otherwise passed on exactly as typed.
pub(super) fn typed_option(cwd: &Path, typed: &str) -> Result<PathBuf, String> {
    if has_parent_component(Path::new(typed)) {
        typed_path(cwd, typed)
    } else {
        Ok(PathBuf::from(typed))
    }
}

/// Adopt user lock entries an earlier build wrote beside a working directory.
///
/// Reports only on stderr and is silent when nothing is stale. A failure is not
/// fatal here: the command that follows checks the store for itself.
pub(super) fn migrate_user_lockfile(target: &PackageScope<'_>, home: &Path) {
    let report = match target.store().migrate_lockfile() {
        Ok(report) => report,
        Err(error) => {
            eprintln!("package: warning: user lockfile migration failed: {error}");
            return;
        }
    };
    for copied in &report.copied {
        eprintln!(
            "package: migrated {}: copied its lock entry from {} (kept unchanged) to {}",
            copied.name,
            copied.source.display(),
            report.destination.display()
        );
    }
    // In the home directory the project store is the user store, and each
    // installed tree has one admission receipt, bound to one lockfile.
    let home = home.canonicalize().ok();
    if report
        .copied
        .iter()
        .any(|copied| copied.source.parent() == home.as_deref())
    {
        eprintln!(
            "package: warning: the home directory shares its package store with the user \
             scope; use --scope user for the copied packages from now on, because \
             project-scope runs from the home directory no longer admit them"
        );
    }
    for skipped in &report.skipped {
        eprintln!(
            "package: warning: not migrated: {} (recorded for a lockfile in {}): {}; \
             reinstall it with --scope user --overwrite",
            skipped.name,
            skipped.source_root.display(),
            skipped.reason
        );
    }
}

/// Report branch pins which an already installed dependency does not record.
/// As in Riela the installed dependency still satisfies the requirement.
pub(super) fn warn_branch_pins<'a>(
    lock: &LockFile,
    acquired: impl IntoIterator<Item = &'a PackageInspection>,
) {
    for inspection in acquired {
        let Some((_, parent)) = &inspection.manifests().workflow else {
            continue;
        };
        // Planning has already rejected malformed requirements.
        for requirement in requirements(inspection).unwrap_or_default() {
            let (Some(pinned), Some(entry)) = (
                requirement.branch.as_deref(),
                lock.packages.get(&requirement.package_id),
            ) else {
                continue;
            };
            if entry.branch.as_deref() != Some(pinned) {
                let recorded = entry.branch.as_deref().map_or_else(
                    || "no branch".to_owned(),
                    |branch| format!("branch {branch}"),
                );
                eprintln!(
                    "package: warning: {} pins dependency {} to branch {pinned}, \
                     but the installed dependency records {recorded}",
                    parent.name, requirement.package_id
                );
            }
        }
    }
}
