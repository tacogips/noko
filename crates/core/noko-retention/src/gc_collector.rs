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
        const STORE: &str = ".noko";
        let path = base.join(STORE);
        match std::fs::symlink_metadata(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
            Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => (),
            Ok(_) | Err(_) => {
                report.skipped.push(path.display().to_string());
                return;
            }
        }
        let Ok(root) = Root::open(&path, true, None) else {
            report.skipped.push(path.display().to_string());
            return;
        };
        let prefixed = |entry: String| format!("{STORE}/{entry}");
        let aged = collect_aged(&root, self.cutoff_ns);
        report
            .removed
            .extend(aged.removed.into_iter().map(prefixed));
        report
            .skipped
            .extend(aged.skipped.into_iter().map(prefixed));
        let databases = [path.join("runtime-message-log.sqlite")];
        let handovers = collect_handovers(&root, &databases);
        report
            .removed
            .extend(handovers.removed.into_iter().map(prefixed));
        report
            .skipped
            .extend(handovers.skipped.into_iter().map(prefixed));
        if project && !handovers.database_unavailable {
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
