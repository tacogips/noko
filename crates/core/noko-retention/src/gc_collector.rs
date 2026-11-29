//! Scope discovery for retention garbage collection.
use crate::{gc::collect_aged, gc_handover::collect_handovers, gc_refs::collect_refs};
use noko_clock::Clock;
use noko_fsafe::Root;
use noko_procrun::ProcessRunner;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;

/// Locations to scan.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GCScope {
    User,
    Project,
    All,
}

/// Aggregated output from GC. Session payloads are never removed.
#[derive(Debug, Default)]
pub struct GCReport {
    pub removed: Vec<String>,
    pub skipped: Vec<String>,
    pub removed_session_count: usize,
}

/// Injected roots, subprocess runner, clock and retention cutoff.
pub struct Collector {
    pub home: PathBuf,
    pub project: PathBuf,
    pub git: PathBuf,
    pub scope: GCScope,
    pub cutoff_ns: i128,
    pub runner: Arc<dyn ProcessRunner>,
    pub clock: Arc<dyn Clock>,
}

impl Collector {
    /// Scan selected scopes and remove only eligible garbage.
    pub async fn collect(&self, cancel: CancellationToken) -> GCReport {
        let mut report = GCReport::default();
        if matches!(self.scope, GCScope::User | GCScope::All) {
            self.collect_scope(&self.home, false, &cancel, &mut report)
                .await;
        }
        if matches!(self.scope, GCScope::Project | GCScope::All) {
            self.collect_scope(&self.project, true, &cancel, &mut report)
                .await;
        }
        report
    }

    async fn collect_scope(
        &self,
        base: &Path,
        project: bool,
        cancel: &CancellationToken,
        report: &mut GCReport,
    ) {
        let mut stores = Vec::new();
        let mut databases = Vec::new();
        let mut invalid = false;
        for name in [".noko", ".riela"] {
            let path = base.join(name);
            match std::fs::symlink_metadata(&path) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => {
                    invalid = true;
                    report.skipped.push(path.display().to_string());
                    continue;
                }
                Ok(meta) if !meta.is_dir() || meta.file_type().is_symlink() => {
                    invalid = true;
                    report.skipped.push(path.display().to_string());
                    continue;
                }
                Ok(_) => (),
            }
            match Root::open(&path, true, None) {
                Ok(root) => {
                    let aged = collect_aged(&root, self.cutoff_ns);
                    report
                        .removed
                        .extend(aged.removed.into_iter().map(|p| format!("{name}/{p}")));
                    report
                        .skipped
                        .extend(aged.skipped.into_iter().map(|p| format!("{name}/{p}")));
                    databases.push(path.join("runtime-message-log.sqlite"));
                    stores.push((name, root));
                }
                Err(_) => {
                    invalid = true;
                    report.skipped.push(path.display().to_string());
                }
            }
        }
        if invalid || stores.is_empty() {
            return;
        }
        for (name, root) in &stores {
            let handovers = collect_handovers(root, &databases);
            if handovers.database_unavailable {
                invalid = true;
            }
            report
                .removed
                .extend(handovers.removed.into_iter().map(|p| format!("{name}/{p}")));
            report
                .skipped
                .extend(handovers.skipped.into_iter().map(|p| format!("{name}/{p}")));
        }
        if project && !invalid {
            let refs = collect_refs(
                base,
                &self.git,
                &databases,
                self.runner.as_ref(),
                self.clock.as_ref(),
                cancel.clone(),
            )
            .await;
            report.removed.extend(refs.removed);
            report.skipped.extend(refs.skipped);
            if refs.unavailable {
                report.skipped.push("git handover refs unavailable".into());
            }
        }
    }
}
