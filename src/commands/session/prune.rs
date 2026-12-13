//! Whole-family retention with transactional deletion and conservative cleanup.
use super::Command;
use crate::{
    cli::exit::ExitStatus,
    composition::{Composition, session_store::LocalSessionStore},
};
use noko_retention::{
    artifacts::{SessionArtifacts, owning_store_roots, user_store_roots},
    exec_lock::SessionExecutionLockRegistry,
    executor::{RecoveryError, RetentionRun, SecondaryCleanup, run_retention},
    executor_family::{
        BotRuntimeRowDeleter, FamilyAdapters, FamilyContext, FamilyExecutionError,
        RetentionFaultHook, RetentionFaultPoint, SessionFamilyDeleter, TaskStateReader,
    },
    family::{ByteKind, Family, FamilyPolicy, Scope, SessionMetadata, SessionStatus},
};
use noko_session::{SessionId, SessionSnapshot};
use noko_sqlitex::turso::params;
use noko_store_sqlite::Connection;
use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
};

/// Usage error for `--scope`, which other pruning commands accept.
pub(super) const SCOPE_REJECTED: &str = "session prune does not accept --scope: it processes the \
configured database store only. Remove --scope, or use `noko gc`";

struct Adapter {
    artifacts: SessionArtifacts,
}
impl TaskStateReader for Adapter {
    fn sessions(&self, conn: &Connection) -> Result<Vec<SessionMetadata>, FamilyExecutionError> {
        let attempt_has_state: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('work_attempts') WHERE name='state')",
            [],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )?;
        let mut stmt = conn
            .prepare("SELECT header_json, length(header_json) FROM workflow_runtime_snapshots")?;
        let rows = stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
        })?;
        let mut result = Vec::new();
        for row in rows {
            let (header, size) = row?;
            let snapshot: SessionSnapshot = serde_json::from_str(&header)
                .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
            let id = snapshot.session_id.as_str();
            let payload_bytes: i64 = conn.query_row("SELECT COALESCE(sum(length(p.payload)),0) FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256 WHERE e.session_id=?1", params![id], |r| r.get(0))?;
            let active_lease: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase != 'released')", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            let active_task = has_active_task(conn, id, attempt_has_state)?;
            let pending_handover: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND pending_handover != 0)", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            let pinned: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM definition_pins WHERE session_id=?1) OR EXISTS(SELECT 1 FROM workflow_loop_baselines WHERE session_id=?1)", params![id], |r| r.get::<_, i64>(0).map(|v| v != 0))?;
            let status = match snapshot.status {
                noko_session::SessionStatus::Created => SessionStatus::Created,
                noko_session::SessionStatus::Running => SessionStatus::Running,
                noko_session::SessionStatus::Suspended => SessionStatus::Suspended,
                noko_session::SessionStatus::Completed => SessionStatus::Completed,
                noko_session::SessionStatus::Failed => SessionStatus::Failed,
                noko_session::SessionStatus::Cancelled => SessionStatus::Cancelled,
            };
            result.push(SessionMetadata {
                session_id: id.to_owned(),
                workflow_id: snapshot.workflow_id.to_string(),
                root_id: snapshot.root_session_id.to_string(),
                parent_id: snapshot.parent_session_id.map(|v| v.to_string()),
                statuses: vec![status],
                updated_at: Some(snapshot.updated_at.timestamp()),
                result_bytes: u64::try_from(size.saturating_add(payload_bytes))
                    .map_err(|_| FamilyExecutionError::InvalidBytes)?,
                message_bytes: 0,
                active_lease,
                active_task,
                pending_handover,
                pins: if pinned {
                    vec!["definition or baseline".into()]
                } else {
                    vec![]
                },
            });
        }
        Ok(result)
    }
}
fn has_active_task(
    conn: &Connection,
    session_id: &str,
    has_state: bool,
) -> Result<bool, FamilyExecutionError> {
    let query = if has_state {
        "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1 AND (state IS NULL OR state NOT IN ('terminal','reconciled')))"
    } else {
        "SELECT EXISTS(SELECT 1 FROM work_attempts WHERE session_id=?1)"
    };
    Ok(conn.query_row(query, params![session_id], |row| {
        row.get::<_, i64>(0).map(|v| v != 0)
    })?)
}
impl BotRuntimeRowDeleter for Adapter {
    fn delete_runtime_rows(&self, _: &Connection, _: &Family) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SessionFamilyDeleter for Adapter {
    fn delete_family_tx(
        &self,
        conn: &Connection,
        family: &Family,
    ) -> Result<(), FamilyExecutionError> {
        let tx = noko_store_sqlite::Tx::from_connection(conn)
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        let ids = family
            .members
            .iter()
            .map(|member| SessionId::new(member.session_id.clone()))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        noko_store_sqlite::payload::delete_family(&tx, &ids)
            .map_err(|_| FamilyExecutionError::ChangedDuringAdmission)?;
        Ok(())
    }
}
impl RetentionFaultHook for Adapter {
    fn check(&self, _: RetentionFaultPoint) -> Result<(), FamilyExecutionError> {
        Ok(())
    }
}
impl SecondaryCleanup for Adapter {
    fn cleanup(&self, session_id: &str) -> Result<bool, RecoveryError> {
        // Artifacts may have a session-named directory. Memory databases are
        // owner-scoped and named by memory ID, not by session; preserve them.
        Ok(self.artifacts.cleanup(session_id))
    }
    fn retained(&self, session_id: &str) -> bool {
        self.artifacts.retained(session_id)
    }
}
fn absolute(path: &Path, cwd: &Path) -> PathBuf {
    if path.is_absolute() {
        path.to_owned()
    } else {
        cwd.join(path)
    }
}
pub(super) fn run(command: &Command, ctx: &Composition) -> Result<ExitStatus, String> {
    let user = user_store_roots(&ctx.app_root);
    let runtime_cfg = ctx.runtime_config().map_err(|e| e.to_string())?;
    let db_path = runtime_cfg.paths.database.clone();
    let dir = db_path
        .parent()
        .ok_or("configured database path has no parent directory")?
        .to_path_buf();
    let _store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
    let lock_root = noko_fsafe::Root::open(&dir.join(".noko/session-locks"), false, None)
        .map_err(|e| e.to_string())?;
    let registry = SessionExecutionLockRegistry::new(lock_root, db_path.clone());
    // The user and project stores own their layout's roots. Any other store
    // shares the application roots, where ownership is unknown.
    let owned = owning_store_roots(&dir, &ctx.app_root, &ctx.home, &ctx.cwd);
    let roots = owned.as_ref().unwrap_or(&user);
    let artifact = runtime_cfg.paths.artifact_root.clone();
    let memory = absolute(
        command
            .value("memory-root")
            .map_or(roots.memory_root.as_path(), Path::new),
        &ctx.cwd,
    );
    let adapter = Adapter {
        artifacts: SessionArtifacts::new(&dir, artifact.clone(), Some(artifact.clone())),
    };
    let hours = command
        .value("retention-hours")
        .unwrap_or("24")
        .parse::<u64>()
        .map_err(|e| e.to_string())?;
    let bytes = command
        .value("max-payload-bytes")
        .unwrap_or("268435456")
        .parse::<u64>()
        .map_err(|e| e.to_string())?;
    let limit = command
        .value("max-families")
        .unwrap_or("100")
        .parse::<usize>()
        .map_err(|e| e.to_string())?;
    let workflows: BTreeSet<String> = command
        .options
        .get("workflow-id")
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .collect();
    let policy = FamilyPolicy {
        max_age_seconds: Some(hours.checked_mul(3600).ok_or("retention hours too large")?),
        max_bytes: Some(bytes),
        family_limit: limit,
        scope: if workflows.is_empty() {
            Scope::AllExcept(BTreeSet::new())
        } else {
            Scope::Explicit(workflows)
        },
        byte_kind: ByteKind::Results,
    };
    let artifact = artifact.to_str().ok_or("invalid artifact path")?;
    let memory = memory.to_str().ok_or("invalid memory path")?;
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
    let run = RetentionRun {
        registry: &registry,
        policy: &policy,
        context: &context,
        adapters: &adapters,
        now: now.timestamp(),
        dry_run: command.options.contains_key("dry-run"),
    };
    let report = run_retention(&run, &adapter).map_err(|e| e.to_string())?;
    // A preview runs no cleanup, so list what a live run would keep.
    if run.dry_run {
        for session_id in &report.selected_session_ids {
            adapter.artifacts.note(session_id);
        }
    }
    let kept_pending = adapter
        .artifacts
        .note_pending(&db_path)
        .map_err(|e| e.to_string())?;
    let mut output = serde_json::json!({"dryRun": run.dry_run, "beforeBytes": report.before_bytes, "remainingBytes": report.remaining_bytes, "deletedFamilies": report.deleted_families, "pendingCleanup": report.pending_cleanup_count, "secondaryOwnershipChanged": report.secondary_ownership_changed, "capAchieved": report.cap_achieved});
    let skipped = adapter.artifacts.skipped();
    if !skipped.is_empty() {
        output["skippedArtifacts"] = serde_json::json!(skipped);
    }
    println!("{output}");
    // Keeping a directory on purpose is not a failed cleanup.
    Ok(
        if report.secondary_ownership_changed > 0
            || (!run.dry_run && report.pending_cleanup_count > kept_pending)
        {
            ExitStatus::Failure
        } else {
            ExitStatus::Success
        },
    )
}

#[cfg(test)]
mod tests {
    use super::has_active_task;
    use noko_sqlitex::turso::{Database, SqliteOptions};

    #[test]
    fn legacy_and_terminal_attempts_are_handled_conservatively() {
        let options = SqliteOptions {
            enable_wal: false,
            multiprocess_wal: false,
            ..SqliteOptions::default()
        };
        let db =
            Database::open_in_memory(&options, tokio_util::sync::CancellationToken::new()).unwrap();
        let conn = db.connection();
        conn.execute_batch("CREATE TABLE work_attempts(session_id TEXT PRIMARY KEY); INSERT INTO work_attempts VALUES('legacy');").unwrap();
        assert!(has_active_task(conn, "legacy", false).unwrap());
        assert!(!has_active_task(conn, "absent", false).unwrap());
        conn.execute_batch("ALTER TABLE work_attempts ADD COLUMN state TEXT; INSERT INTO work_attempts VALUES('done','terminal'),('running','running');").unwrap();
        assert!(has_active_task(conn, "legacy", true).unwrap());
        assert!(!has_active_task(conn, "done", true).unwrap());
        assert!(has_active_task(conn, "running", true).unwrap());
    }
}
