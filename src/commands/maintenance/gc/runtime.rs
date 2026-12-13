//! Retention policy resolution and execution for one storage target.
use super::adapter::Adapter;
use super::targets::Target;
use super::{Command, Composition};
use noko_retention::{
    artifacts::SessionArtifacts,
    config::{CategoryPolicy, load_policy_with_sources},
    exec_lock::SessionExecutionLockRegistry,
    executor::{
        RetentionReport, RetentionRun, preview_orphan_locks, run_retention,
        run_retention_preserving_messages,
    },
    executor_family::{FamilyAdapters, FamilyContext},
    family::{ByteKind, FamilyPolicy, Scope},
    logplan::{LogEntry, LogPolicy, plan_logs, unlink_if_unchanged},
    report::{
        CategoryReport, CategoryState, OrphanLockReport, PolicySnapshot, PolicySource,
        ReclamationReport, SkippedArtifact, category_state,
    },
    store_layout::{self, StoreLayout},
};
use std::{collections::BTreeSet, path::Path};

fn apply_options(command: &Command, name: &str, policy: &mut CategoryPolicy) -> Result<(), String> {
    for (suffix, limit) in [
        ("max-age-days", 36_500_u64),
        ("max-total-bytes", 1_u64 << 50),
    ] {
        let key = format!("{name}-{suffix}");
        if let Some(value) = command.value(&key) {
            if policy.keep_forever {
                return Err(format!("Cannot override {name}: keepForever is enabled"));
            }
            let parsed = value
                .parse::<u64>()
                .ok()
                .filter(|v| (1..=limit).contains(v))
                .ok_or_else(|| format!("--{key} must be an integer between 1 and {limit}"))?;
            if suffix == "max-age-days" {
                policy.max_age_days = Some(parsed as u32);
            } else {
                policy.max_total_bytes = Some(parsed);
            }
        }
    }
    Ok(())
}
/// Reject out-of-range retention flags even when no target will use them.
pub(super) fn validate_options(command: &Command) -> Result<(), String> {
    for name in ["results", "messages", "logs"] {
        apply_options(command, name, &mut CategoryPolicy::default())?;
    }
    Ok(())
}
fn family_policy(p: &CategoryPolicy, kind: ByteKind) -> FamilyPolicy {
    FamilyPolicy {
        max_age_seconds: p.max_age_days.map(|v| u64::from(v) * 86400),
        max_bytes: p.max_total_bytes,
        family_limit: 500,
        scope: Scope::AllExcept(if matches!(kind, ByteKind::Results) {
            p.keep_workflow_ids.clone()
        } else {
            BTreeSet::new()
        }),
        byte_kind: kind,
    }
}
fn enabled(p: &CategoryPolicy) -> bool {
    !p.keep_forever && (p.max_age_days.is_some() || p.max_total_bytes.is_some())
}
/// Effective limits for one target after command-line overrides.
pub(super) struct Policy {
    pub(super) results: CategoryPolicy,
    pub(super) messages: CategoryPolicy,
    pub(super) logs: CategoryPolicy,
    /// Messages have their own policy instead of following results.
    pub(super) independent: bool,
    sources: [PolicySource; 3],
}

impl Policy {
    /// `project` is the home directory for targets that ignore project settings.
    pub(super) fn load(
        command: &Command,
        ctx: &Composition,
        project: &Path,
    ) -> Result<Self, String> {
        Self::resolve(command, ctx, project, true)
    }

    /// Policy for reporting when there is no target: nothing can be removed, so
    /// an override of a `keepForever` category is skipped instead of rejected.
    pub(super) fn load_without_target(
        command: &Command,
        ctx: &Composition,
        project: &Path,
    ) -> Result<Self, String> {
        Self::resolve(command, ctx, project, false)
    }

    fn resolve(
        command: &Command,
        ctx: &Composition,
        project: &Path,
        has_target: bool,
    ) -> Result<Self, String> {
        let (mut cfg, configured) =
            load_policy_with_sources(&ctx.home, project, &ctx.env).map_err(|e| e.to_string())?;
        let apply = |name: &str, policy: &mut CategoryPolicy| {
            if has_target || !policy.keep_forever {
                apply_options(command, name, policy)
            } else {
                Ok(())
            }
        };
        apply("results", &mut cfg.results)?;
        apply("logs", &mut cfg.logs)?;
        let overridden = |name: &str| {
            ["max-age-days", "max-total-bytes"]
                .iter()
                .any(|suffix| command.value(&format!("{name}-{suffix}")).is_some())
        };
        let mut messages = cfg.messages.unwrap_or_default();
        apply("messages", &mut messages)?;
        // An empty `messages` object configures nothing, so it follows results.
        let independent = category_state(&messages) != CategoryState::NotConfigured;
        let source = |name: &str, configured: bool| {
            if overridden(name) {
                PolicySource::Override
            } else if configured {
                PolicySource::Configured
            } else {
                PolicySource::BuiltInDefault
            }
        };
        Ok(Self {
            sources: [
                source("results", configured.results),
                source("messages", configured.messages),
                source("logs", configured.logs),
            ],
            results: cfg.results,
            messages,
            logs: cfg.logs,
            independent,
        })
    }
}

fn snapshot(policy: &CategoryPolicy) -> Option<PolicySnapshot> {
    (category_state(policy) == CategoryState::Active).then_some(PolicySnapshot {
        max_age_days: policy.max_age_days,
        max_total_bytes: policy.max_total_bytes,
    })
}

/// What retention observed and changed in one session store.
#[derive(Default)]
pub(super) struct StoreRun {
    pub(super) results: Option<RetentionReport>,
    pub(super) messages: Option<RetentionReport>,
    pub(super) orphan_locks: Option<OrphanLockReport>,
    pub(super) reclamation: Vec<ReclamationReport>,
    pub(super) skipped_artifacts: Vec<SkippedArtifact>,
}

/// Apply results and messages retention to a target's session store.
pub(super) fn run_store(target: &Target, policy: &Policy, dry: bool) -> Result<StoreRun, String> {
    let mut outcome = StoreRun::default();
    let results = enabled(&policy.results);
    let messages = policy.independent && enabled(&policy.messages);
    let database = &target.database;
    let dir = database.parent().ok_or("invalid database path")?;
    let adapter = Adapter {
        artifacts: SessionArtifacts::new(
            dir,
            target.artifact_root.clone(),
            target.artifacts_bound.then(|| target.artifact_root.clone()),
        ),
        memory: target.memory_root.clone(),
    };
    if !results && !messages {
        // Nothing is pruned, but kept directories of earlier runs stay listed.
        // An unsupported store is reported only by a run that would prune it.
        if matches!(store_layout::admit_db_file(database), Ok(StoreLayout::Noko)) {
            adapter
                .artifacts
                .note_pending(database)
                .map_err(|e| e.to_string())?;
            outcome.skipped_artifacts = adapter.artifacts.skipped();
        }
        return Ok(outcome);
    }
    outcome.orphan_locks = Some(OrphanLockReport::default());
    if store_layout::admit_db_file(database).map_err(|e| e.to_string())? == StoreLayout::Absent {
        if !dry {
            outcome
                .reclamation
                .push(ReclamationReport::observe(database, 0, false));
        }
        return Ok(outcome);
    }
    let file_bytes_before = std::fs::metadata(database)
        .map_err(|e| e.to_string())?
        .len();
    let lock_dir = dir.join(".noko/session-locks");
    // A dry run must not create a session store or lock directory.
    if !dry {
        noko_fsafe::ensure_private_dir(&lock_dir, &Default::default())
            .map_err(|e| e.to_string())?;
    }
    let has_locks = lock_dir.exists();
    let lock_path = if has_locks { &lock_dir } else { dir };
    let lock_root = noko_fsafe::Root::open(lock_path, false, None).map_err(|e| e.to_string())?;
    let registry = SessionExecutionLockRegistry::new(lock_root, database.clone());
    let artifact = adapter
        .artifacts
        .artifact_root()
        .to_str()
        .ok_or("invalid artifact path")?;
    let memory = adapter.memory.to_str().ok_or("invalid memory path")?;
    let now = chrono::Utc::now();
    let timestamp = now.to_rfc3339();
    let context = FamilyContext {
        artifact_root: artifact,
        memory_root: memory,
        pruned_at: &timestamp,
    };
    let adapters = FamilyAdapters {
        reader: &adapter,
        bot_deleter: &adapter,
        family_deleter: &adapter,
        fault: &adapter,
    };
    let execute = |family: &FamilyPolicy, preserve: bool| {
        let run = RetentionRun {
            registry: &registry,
            policy: family,
            context: &context,
            adapters: &adapters,
            now: now.timestamp(),
            dry_run: dry,
        };
        if preserve {
            run_retention_preserving_messages(&run, &adapter)
        } else {
            run_retention(&run, &adapter)
        }
        .map_err(|e| e.to_string())
    };
    if results {
        let family = family_policy(&policy.results, ByteKind::Results);
        let report = execute(&family, policy.independent)?;
        // A preview runs no cleanup, so list what a live run would keep.
        if dry {
            for session_id in &report.selected_session_ids {
                adapter.artifacts.note(session_id);
            }
        }
        outcome.results = Some(report);
    }
    if messages {
        let family = family_policy(&policy.messages, ByteKind::Messages);
        outcome.messages = Some(execute(&family, false)?);
    }
    // Results retention sweeps orphan locks itself; otherwise they are only counted.
    outcome.orphan_locks = Some(match &outcome.results {
        Some(report) if !dry => OrphanLockReport {
            selected_count: report.orphan_locks_selected as u64,
            removed_count: report.orphan_locks_removed as u64,
            skipped_busy: report.orphan_locks_busy as u64,
        },
        _ if has_locks => {
            let family = family_policy(
                if results {
                    &policy.results
                } else {
                    &policy.messages
                },
                ByteKind::Results,
            );
            preview_orphan_locks(&RetentionRun {
                registry: &registry,
                policy: &family,
                context: &context,
                adapters: &adapters,
                now: now.timestamp(),
                dry_run: true,
            })
            .map_err(|e| e.to_string())?
        }
        _ => OrphanLockReport::default(),
    });
    adapter
        .artifacts
        .note_pending(database)
        .map_err(|e| e.to_string())?;
    outcome.skipped_artifacts = adapter.artifacts.skipped();
    if !dry {
        let physical_scrub_pending = outcome
            .results
            .as_ref()
            .is_some_and(|r| r.physical_scrub_pending)
            || outcome
                .messages
                .as_ref()
                .is_some_and(|r| r.physical_scrub_pending);
        outcome
            .reclamation
            .push(ReclamationReport::observe_with_scrub_pending(
                database,
                file_bytes_before,
                results,
                physical_scrub_pending,
            ));
    }
    Ok(outcome)
}

fn category(report: &RetentionReport, policy: &CategoryPolicy) -> CategoryReport {
    let mut value = CategoryReport::inactive(category_state(policy));
    value.policy = snapshot(policy);
    value.selected_count = report.selected_families as u64;
    value.removed_count = report.deleted_families as u64;
    value.selected_bytes = report.selected_bytes;
    value.removed_bytes = report.removed_bytes;
    value.before_bytes = report.before_bytes;
    value.remaining_bytes = report.remaining_bytes;
    value.cap_achieved = policy
        .max_total_bytes
        .map(|cap| report.remaining_bytes <= cap && report.pending_cleanup_count == 0);
    value.pending_cleanup_count = report.pending_cleanup_count;
    value.work_limit_reached = report.work_limit_reached;
    value.orphan_session_count = report.orphan_sessions as u64;
    value.physical_scrub_pending = report.physical_scrub_pending;
    value.protect(&report.protected);
    value
}

/// Results and messages statistics in the per-target report shape.
pub(super) fn categories(
    run: &StoreRun,
    policy: &Policy,
    dry: bool,
) -> (CategoryReport, CategoryReport) {
    let mut results = run.results.as_ref().map_or_else(
        || {
            let mut report = CategoryReport::inactive(category_state(&policy.results));
            report.policy = snapshot(&policy.results);
            report
        },
        |r| category(r, &policy.results),
    );
    // As Riela, `messages` gets no `policy` when no store was examined.
    let mut messages = match &run.messages {
        Some(report) => category(report, &policy.messages),
        None => CategoryReport::inactive(category_state(&policy.messages)),
    };
    if let Some(report) = &run.results
        && !policy.independent
        && !dry
    {
        messages.removed_count = report.deleted_families as u64;
        messages.removed_bytes = report.followed_message_bytes;
    }
    results.policy_source = Some(policy.sources[0]);
    messages.policy_source = Some(policy.sources[1]);
    (results, messages)
}

/// The logs report of a target before any log is examined.
pub(super) fn logs_report(policy: &Policy) -> CategoryReport {
    let mut report = CategoryReport::inactive(category_state(&policy.logs));
    report.policy = snapshot(&policy.logs);
    report.policy_source = Some(policy.sources[2]);
    report
}

/// Prune the logs directory of a target, if it has one.
pub(super) fn run_logs(
    path: Option<&Path>,
    policy: &Policy,
    dry: bool,
) -> Result<CategoryReport, String> {
    let logs = &policy.logs;
    let mut report = logs_report(policy);
    let Some(path) = path.filter(|path| enabled(logs) && path.exists()) else {
        return Ok(report);
    };
    let root = noko_fsafe::Root::open(path, false, None).map_err(|e| e.to_string())?;
    let mut entries = Vec::new();
    for name in root.names_at("").map_err(|e| e.to_string())? {
        if let Ok(stat) = root.stat_at(&name) {
            entries.push(LogEntry { name, stat });
        }
    }
    let plan = plan_logs(
        entries,
        LogPolicy {
            max_age_seconds: logs.max_age_days.map(|v| u64::from(v) * 86400),
            max_bytes: logs.max_total_bytes,
            removal_limit: 1000,
        },
        chrono::Utc::now().timestamp(),
    )
    .ok_or("invalid log policy")?;
    report.before_bytes = plan.before_bytes;
    report.selected_count = plan.selected.len() as u64;
    report.selected_bytes = plan.selected.iter().map(|entry| entry.stat.info.size).sum();
    report.work_limit_reached = plan.work_limit_reached;
    report.protected = plan.protected;
    if !dry {
        for entry in &plan.selected {
            if unlink_if_unchanged(&root, entry).map_err(|e| e.to_string())? {
                report.removed_count += 1;
                report.removed_bytes += entry.stat.info.size;
            } else {
                *report
                    .protected
                    .entry("changedDuringAdmission".into())
                    .or_default() += 1;
            }
        }
    }
    report.remaining_bytes = plan.before_bytes.saturating_sub(if dry {
        report.selected_bytes
    } else {
        report.removed_bytes
    });
    report.cap_achieved = logs
        .max_total_bytes
        .map(|cap| report.remaining_bytes <= cap);
    Ok(report)
}

fn add(total: &mut Option<RetentionReport>, next: &RetentionReport) {
    let total = total.get_or_insert_with(|| RetentionReport {
        cap_achieved: true,
        ..RetentionReport::default()
    });
    total.selected_families += next.selected_families;
    total.deleted_families += next.deleted_families;
    total.protected_families += next.protected_families;
    total.execution_locked += next.execution_locked;
    total.changed_during_admission += next.changed_during_admission;
    total.pending_cleanup_count += next.pending_cleanup_count;
    total.before_bytes = total.before_bytes.saturating_add(next.before_bytes);
    total.remaining_bytes = total.remaining_bytes.saturating_add(next.remaining_bytes);
    total.cap_achieved &= next.cap_achieved;
    total.work_limit_reached |= next.work_limit_reached;
    total.physical_scrub_pending |= next.physical_scrub_pending;
}

fn legacy(r: &RetentionReport) -> serde_json::Value {
    let mut value = serde_json::json!({"state":"active","selectedFamilies":r.selected_families,"deletedFamilies":r.deleted_families,"protectedFamilies":r.protected_families,"beforeBytes":r.before_bytes,"remainingBytes":r.remaining_bytes,"capAchieved":r.cap_achieved,"workLimitReached":r.work_limit_reached,"executionLocked":r.execution_locked,"changedDuringAdmission":r.changed_during_admission,"pendingCleanup":r.pending_cleanup_count});
    if r.physical_scrub_pending {
        value["physicalScrubPending"] = serde_json::Value::Bool(true);
    }
    value
}
fn inactive(state: &str) -> serde_json::Value {
    serde_json::json!({"state":state,"selectedFamilies":0,"deletedFamilies":0,"protectedFamilies":0,"beforeBytes":0,"remainingBytes":0,"capAchieved":true})
}

/// Totals across targets for the top-level `results`, `messages`, and `logs` fields.
#[derive(Default)]
pub(super) struct Totals {
    results: Option<RetentionReport>,
    messages: Option<RetentionReport>,
    log_selected: u64,
    log_removed: u64,
    log_before: u64,
    log_remaining: u64,
    /// Some target stayed above its own log byte cap.
    log_cap_missed: bool,
}

impl Totals {
    pub(super) fn add_store(&mut self, run: &StoreRun) {
        if let Some(report) = &run.results {
            add(&mut self.results, report);
        }
        if let Some(report) = &run.messages {
            add(&mut self.messages, report);
        }
    }

    pub(super) fn add_logs(&mut self, report: &CategoryReport) {
        self.log_selected += report.selected_count;
        self.log_removed += report.removed_count;
        self.log_before = self.log_before.saturating_add(report.before_bytes);
        self.log_remaining = self.log_remaining.saturating_add(report.remaining_bytes);
        self.log_cap_missed |= report.cap_achieved == Some(false);
    }

    /// `policy` supplies the state of categories that examined no store.
    pub(super) fn values(
        &self,
        policy: &Policy,
    ) -> (serde_json::Value, serde_json::Value, serde_json::Value) {
        let state = |value: &CategoryPolicy| match category_state(value) {
            CategoryState::KeepForever => "keepForever",
            CategoryState::Active => "active",
            CategoryState::NotConfigured => "inactive",
        };
        let results = self
            .results
            .as_ref()
            .map_or_else(|| inactive(state(&policy.results)), legacy);
        let messages = self.messages.as_ref().map_or_else(
            || {
                inactive(if policy.independent {
                    state(&policy.messages)
                } else {
                    "followsResults"
                })
            },
            legacy,
        );
        let logs = serde_json::json!({"state":state(&policy.logs),"selected":self.log_selected,"removed":self.log_removed,"beforeBytes":self.log_before,"remainingBytes":self.log_remaining,"capAchieved":!self.log_cap_missed});
        (results, messages, logs)
    }
}

#[cfg(test)]
mod tests {
    use super::{CategoryPolicy, Command, apply_options};
    use crate::cli::toplevel::TopLevel;
    use std::collections::BTreeMap;

    fn command(key: &str, value: &str) -> Command {
        Command {
            top: TopLevel::Gc,
            operation: String::new(),
            positional: Vec::new(),
            options: BTreeMap::from([(key.to_owned(), vec![value.to_owned()])]),
            help: false,
        }
    }

    #[test]
    fn retention_options_enforce_bounds_for_every_category() {
        for category in ["results", "messages", "logs"] {
            for (suffix, max) in [
                ("max-age-days", 36_500_u64),
                ("max-total-bytes", 1_u64 << 50),
            ] {
                let key = format!("{category}-{suffix}");
                for value in [
                    "0".to_owned(),
                    (max + 1).to_string(),
                    "-1".to_owned(),
                    "bad".to_owned(),
                ] {
                    assert!(
                        apply_options(
                            &command(&key, &value),
                            category,
                            &mut CategoryPolicy::default()
                        )
                        .is_err(),
                        "accepted {key}={value}"
                    );
                }
                for value in [1, max] {
                    assert!(
                        apply_options(
                            &command(&key, &value.to_string()),
                            category,
                            &mut CategoryPolicy::default()
                        )
                        .is_ok(),
                        "rejected {key}={value}"
                    );
                }
            }
        }
    }

    #[test]
    fn retention_options_cannot_override_keep_forever() {
        let mut policy = CategoryPolicy {
            keep_forever: true,
            ..CategoryPolicy::default()
        };
        let error = apply_options(
            &command("results-max-age-days", "1"),
            "results",
            &mut policy,
        )
        .unwrap_err();
        assert!(error.contains("keepForever"));
        assert!(policy.keep_forever);
        assert_eq!(policy.max_age_days, None);
    }
}
