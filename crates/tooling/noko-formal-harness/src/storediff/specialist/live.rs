use super::*;

/// Compare task version and capacity against the oracle.
pub fn compare_task_operations(oracle: &Path) -> Result<(), String> {
    let dir = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let root = dir.path().canonicalize().map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::schema::open(&root).map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::SqliteStore::from_database(db);
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().map_err(|e| e.to_string())?;
    let now = DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .map_err(|e| e.to_string())?
        .with_timezone(&Utc);
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| format!("oracle: {e}"))?;
    store
        .ingest_request("a", "principal", b"request", now)
        .map_err(|e| e.to_string())?;
    if store
        .ingest_request("a", "principal", b"request", now)
        .map_err(|e| e.to_string())?
    {
        return Err("duplicate intake created another task".into());
    }
    let before = rows(&db)?;
    let full_before = snapshot(&db)?;
    if !matches!(
        store.ingest_request("a", "principal", b"different", now),
        Err(SpecialistError::Conflict(_))
    ) || rows(&db)? != before
        || snapshot(&db)? != full_before
    {
        return Err("conflicting intake did not reject without mutation".into());
    }
    for (version, capacity, should_succeed) in [(1, 1, false), (0, 0, false), (0, 1, true)] {
        let before = rows(&db)?;
        let full_before = snapshot(&db)?;
        let task = before.first().ok_or("missing task")?;
        let mutation = query(
            &pool,
            "mutateTask",
            json!({"expectedVersion": version.to_string(), "row": task}),
        )?;
        let assignment = query(
            &pool,
            "assignTask",
            json!({"owner":"owner", "capacity":capacity.to_string(), "rows":before}),
        )?;
        let count = query(
            &pool,
            "ownerActiveCount",
            json!({"owner":"owner", "rows":before}),
        )?;
        if count != json!("0") {
            return Err(format!("unexpected owner count: {count}"));
        }
        let result = store.claim("a", version, "owner", capacity, now);
        let expected = mutation.get("ok").is_some() && !assignment.is_null();
        let actual_class = match &result {
            Ok(()) => None,
            Err(SpecialistError::TaskVersionConflict) => Some("version_conflict"),
            Err(SpecialistError::CapacityExceeded) => Some("capacity_exceeded"),
            Err(_) => Some("other"),
        };
        let expected_class = if mutation.get("error").is_some() {
            Some("version_conflict")
        } else if assignment.is_null() {
            Some("capacity_exceeded")
        } else {
            None
        };
        if actual_class != expected_class || expected != should_succeed {
            return Err(format!(
                "claim disagreement: store={result:?} mutation={mutation} assignment={assignment}"
            ));
        }
        let after = rows(&db)?;
        if !expected && (after != before || snapshot(&db)? != full_before) {
            return Err("rejected claim changed task rows".into());
        }
        if expected && (after[0]["version"] != json!("1") || after[0]["owner"] != json!("owner")) {
            return Err(format!("claim projection differs: {after:?}"));
        }
    }
    // A second task sees a nonzero active count and must be rejected at capacity.
    store
        .ingest_request("b", "principal", b"request", now)
        .map_err(|e| e.to_string())?;
    let before = rows(&db)?;
    let count = query(
        &pool,
        "ownerActiveCount",
        json!({"owner":"owner", "rows":before}),
    )?;
    let sql_count = db.transaction(|tx| {
        tx.connection().query_row("SELECT count(*) FROM specialist_tasks WHERE owner='owner' AND state IN ('queued','running','needs_clarification','cancel_requested')", [], |row| row.get::<_, i64>(0))
            .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
    }).map_err(|e| e.to_string())?;
    if count != json!(sql_count.to_string()) || sql_count != 1 {
        return Err(format!(
            "owner count differs: oracle={count} sqlite={sql_count}"
        ));
    }
    let assignment = query(
        &pool,
        "assignTask",
        json!({"owner":"owner", "capacity":"1", "rows":before}),
    )?;
    let full_before = snapshot(&db)?;
    let result = store.claim("b", 0, "owner", 1, now);
    if !assignment.is_null()
        || !matches!(result, Err(SpecialistError::CapacityExceeded))
        || snapshot(&db)? != full_before
    {
        return Err(format!(
            "nonzero capacity disagreement: {result:?} {assignment}"
        ));
    }
    for version in [0_i64, 1] {
        let before = rows(&db)?;
        let full_before = snapshot(&db)?;
        let modeled = query(
            &pool,
            "mutateTask",
            json!({"expectedVersion": version.to_string(), "row":before[0]}),
        )?;
        let result = store.transition("a", version, TaskState::Queued, TaskState::Running, now);
        let actual_class = match &result {
            Ok(()) => None,
            Err(SpecialistError::TaskVersionConflict) => Some("version_conflict"),
            Err(_) => Some("other"),
        };
        let expected_class = modeled.get("error").map(|_| "version_conflict");
        if actual_class != expected_class {
            return Err(format!("transition disagreement: {result:?}, {modeled}"));
        }
        let after = rows(&db)?;
        if result.is_err() && (after != before || snapshot(&db)? != full_before) {
            return Err("rejected transition changed task rows".into());
        }
        if let Some(expected) = modeled.get("ok")
            && after[0] != *expected
        {
            return Err(format!(
                "transition projection differs: {after:?} vs {expected}"
            ));
        }
    }
    Ok(())
}

/// Compare lease fencing and takeover against the oracle.
pub fn compare_lease_operations(oracle: &Path) -> Result<(), String> {
    let dir = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let root = dir.path().canonicalize().map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::schema::open(&root).map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::SqliteStore::from_database(db);
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().map_err(|e| e.to_string())?;
    let time = |n| DateTime::from_timestamp(n, 0).ok_or_else(|| "invalid timestamp".to_owned());
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| format!("oracle: {e}"))?;
    let first = store
        .acquire_lease("service", "a", time(1)?, time(3)?)
        .map_err(|e| e.to_string())?
        .ok_or("initial lease rejected")?;
    let row =
        json!({"holder":first.holder,"generation":first.generation.to_string(),"staleAfter":"3"});
    for now in [3_i64, 4] {
        let expected = query(
            &pool,
            "takeoverLease",
            json!({"now":now.to_string(),"newHolder":"b","lease":row}),
        )?;
        let before = snapshot(&db)?;
        let actual = store
            .acquire_lease("service", "b", time(now)?, time(3)?)
            .map_err(|e| e.to_string())?;
        if actual.is_none() && snapshot(&db)? != before {
            return Err("rejected lease takeover changed snapshot".into());
        }
        if actual.is_some() != !expected.is_null() {
            return Err(format!("lease takeover mismatch: {actual:?} {expected}"));
        }
        if let Some(actual) = actual
            && (expected["holder"] != json!(actual.holder)
                || expected["generation"] != json!(actual.generation.to_string()))
        {
            return Err(format!(
                "lease takeover row mismatch: {actual:?} {expected}"
            ));
        }
    }
    let lease = json!({"holder":"b","generation":"2","staleAfter":"3"});
    for generation in [1_i64, 2] {
        let expected = query(
            &pool,
            "renewLease",
            json!({"gen":generation.to_string(),"staleAfter":"5","lease":lease}),
        )?;
        let before = snapshot(&db)?;
        let actual = store
            .renew_lease("service", "b", generation, time(5)?)
            .map_err(|e| e.to_string())?;
        if !actual && snapshot(&db)? != before {
            return Err("rejected lease renewal changed snapshot".into());
        }
        if actual != (expected != lease) {
            return Err(format!("lease renewal mismatch: {actual} {expected}"));
        }
    }
    let lease = json!({"holder":"b","generation":"2","staleAfter":"5"});
    for generation in [1_i64, 2] {
        let expected = query(
            &pool,
            "releaseLease",
            json!({"gen":generation.to_string(),"lease":lease}),
        )?;
        let before = snapshot(&db)?;
        let actual = store
            .release_lease("service", "b", generation)
            .map_err(|e| e.to_string())?;
        if !actual && snapshot(&db)? != before {
            return Err("rejected lease release changed snapshot".into());
        }
        if actual != expected.is_null() {
            return Err(format!("lease release mismatch: {actual} {expected}"));
        }
    }
    Ok(())
}

/// Compare delivery and fencing against the oracle.
pub fn compare_delivery_operations(oracle: &Path) -> Result<(), String> {
    let dir = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let root = dir.path().canonicalize().map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::schema::open(&root).map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::SqliteStore::from_database(db);
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().map_err(|e| e.to_string())?;
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| format!("oracle: {e}"))?;
    let time = |n| DateTime::from_timestamp(n, 0).ok_or_else(|| "invalid timestamp".to_owned());
    store
        .ingest_request("task", "principal", b"request", time(1)?)
        .map_err(|e| e.to_string())?;
    let pending = json!({"kind":"pending","fields":{}});
    let delivering = json!({"kind":"delivering","fields":{"gen":"1"}});
    let selected = query(
        &pool,
        "selectHeadOfLine",
        json!({"_a":[{"status":pending}]}),
    )?;
    let head = store
        .select_outbox_head("task", "principal", time(1)?)
        .map_err(|e| e.to_string())?
        .ok_or("pending head missing")?;
    if selected != json!({"status":outbox_projection(&db, head.seq, 1)?}) {
        return Err("oracle selected a different pending head".into());
    }
    let generation = store
        .begin_delivery(&head, time(1)?, time(3)?)
        .map_err(|e| e.to_string())?
        .ok_or("begin failed")?;
    if outbox_projection(&db, head.seq, 1)? != delivering {
        return Err("delivery projection differs".into());
    }
    if generation != 1 {
        return Err("unexpected generation".into());
    }
    let selected = query(
        &pool,
        "selectHeadOfLine",
        json!({"_a":[{"status":delivering}]}),
    )?;
    if !selected.is_null()
        || store
            .select_outbox_head("task", "principal", time(1)?)
            .map_err(|e| e.to_string())?
            .is_some()
    {
        return Err("delivering head was not blocked".into());
    }
    let rejected = query(
        &pool,
        "completeDelivery",
        json!({"gen":"0","st":delivering}),
    )?;
    let before = snapshot(&db)?;
    let actual = store.complete_delivery(head.seq, 0);
    if snapshot(&db)? != before {
        return Err("stale completion changed snapshot".into());
    }
    if rejected[1] != json!(false) || !matches!(actual, Err(SpecialistError::DeliveryFence)) {
        return Err("stale completion accepted".into());
    }
    let completed = query(
        &pool,
        "completeDelivery",
        json!({"gen":"1","st":delivering}),
    )?;
    if completed[1] != json!(true) {
        return Err("oracle rejected completion".into());
    }
    store
        .complete_delivery(head.seq, generation)
        .map_err(|e| e.to_string())?;
    if outbox_projection(&db, head.seq, 1)? != completed[0] {
        return Err("completed projection differs".into());
    }
    store
        .ingest_request("second", "principal", b"request", time(1)?)
        .map_err(|e| e.to_string())?;
    let head = store
        .select_outbox_head("second", "principal", time(1)?)
        .map_err(|e| e.to_string())?
        .ok_or("second head missing")?;
    let generation = store
        .begin_delivery(&head, time(1)?, time(3)?)
        .map_err(|e| e.to_string())?
        .ok_or("second begin failed")?;
    if store
        .fence_stale_delivering(time(3)?)
        .map_err(|e| e.to_string())?
        != 0
    {
        return Err("fenced at deadline".into());
    }
    let fenced = query(&pool, "fenceStaleDelivering", json!({"_a":delivering}))?;
    if fenced["kind"] != json!("uncertain")
        || store
            .fence_stale_delivering(time(4)?)
            .map_err(|e| e.to_string())?
            != 1
    {
        return Err("stale fence mismatch".into());
    }
    if outbox_projection(&db, head.seq, 4)? != fenced {
        return Err("fenced projection differs".into());
    }
    let before_reconcile = snapshot(&db)?;
    if query(&pool, "canAutoRetry", json!({"_a":fenced}))? != json!(false)
        || store
            .reconcile_uncertain(head.seq, false)
            .map_err(|e| e.to_string())?
    {
        return Err("uncertain delivery retried".into());
    }
    if snapshot(&db)? != before_reconcile {
        return Err("rejected reconciliation changed snapshot".into());
    }
    if !store
        .reconcile_uncertain(head.seq, true)
        .map_err(|e| e.to_string())?
    {
        return Err("reconciliation failed".into());
    }
    store
        .ingest_request("third", "principal", b"request", time(1)?)
        .map_err(|e| e.to_string())?;
    let head = store
        .select_outbox_head("third", "principal", time(1)?)
        .map_err(|e| e.to_string())?
        .ok_or("third head missing")?;
    let new_generation = store
        .begin_delivery(&head, time(1)?, time(3)?)
        .map_err(|e| e.to_string())?
        .ok_or("third begin failed")?;
    let before_failure = snapshot(&db)?;
    if store
        .fail_delivery(head.seq, generation + 1, time(1)?, Some(2))
        .map_err(|e| e.to_string())?
    {
        return Err("stale failure accepted".into());
    }
    if snapshot(&db)? != before_failure {
        return Err("stale failure changed snapshot".into());
    }
    if !store
        .fail_delivery(head.seq, new_generation, time(1)?, Some(2))
        .map_err(|e| e.to_string())?
    {
        return Err("retryable failure rejected".into());
    }
    // A retryable failure projects to pending only once its retry deadline has
    // elapsed; the model has no representation for the blocked interval.
    if outbox_projection(&db, head.seq, 2)?["kind"] != json!("uncertain")
        || outbox_projection(&db, head.seq, 3)? != pending
    {
        return Err("retry projection differs".into());
    }
    let retry_model = query(&pool, "canAutoRetry", json!({"_a":pending}))?;
    if retry_model != json!(true) {
        return Err("oracle rejected eligible retry".into());
    }
    if store
        .select_outbox_head("third", "principal", time(2)?)
        .map_err(|e| e.to_string())?
        .is_some()
        || store
            .select_outbox_head("third", "principal", time(3)?)
            .map_err(|e| e.to_string())?
            .is_none()
    {
        return Err("retry deadline mismatch".into());
    }
    Ok(())
}

/// Compare launch phases and exercise reopen operations.
pub fn compare_launch_operations(oracle: &Path) -> Result<(), String> {
    use noko_session::{SessionId, SessionSnapshot, SessionStatus};
    use noko_specialist::dispatch::LaunchPhase;
    let dir = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let root = dir.path().canonicalize().map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::schema::open(&root).map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::SqliteStore::from_database(db);
    let store = SqliteSpecialistStore::new(&db);
    store.init_schema().map_err(|e| e.to_string())?;
    let now = DateTime::from_timestamp(1, 0).ok_or("invalid timestamp")?;
    let id = SessionId::new("child").map_err(|e| e.to_string())?;
    let child = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: noko_workflow::model::WorkflowId::new("workflow")
            .map_err(|e| e.to_string())?,
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    store
        .reserve_dispatch("dispatch", "task", &child)
        .map_err(|e| e.to_string())?;
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| format!("oracle: {e}"))?;
    let phase = |kind| json!({"kind":kind,"fields":{}});
    let before_skip = snapshot(&db)?;
    let skip = query(
        &pool,
        "advanceLaunchPhase",
        json!({"cur":phase("preflighted"),"next":phase("monitorBound")}),
    )?;
    if skip.is_null()
        || !matches!(
            store.advance_launch_phase("dispatch", LaunchPhase::MonitorBound),
            Err(SpecialistError::InvalidLaunchPhase)
        )
    {
        return Err("launch_requires_adjacent_phase divergence changed".into());
    }
    if snapshot(&db)? != before_skip {
        return Err("rejected phase skip changed snapshot".into());
    }
    let expected = query(
        &pool,
        "advanceLaunchPhase",
        json!({"cur":phase("preflighted"),"next":phase("launchAuthorized")}),
    )?;
    if expected != phase("launchAuthorized") {
        return Err(format!("unexpected launch model: {expected}"));
    }
    store
        .advance_launch_phase("dispatch", LaunchPhase::LaunchAuthorized)
        .map_err(|e| e.to_string())?;
    if dispatch_phase(&db)? != expected {
        return Err("launch phase projection differs".into());
    }
    store
        .reopen_unstarted("dispatch")
        .map_err(|e| e.to_string())?;
    if dispatch_phase(&db)? != phase("preflighted") {
        return Err("reopen did not reset phase".into());
    }
    store
        .advance_launch_phase("dispatch", LaunchPhase::LaunchAuthorized)
        .map_err(|e| e.to_string())?;
    store
        .advance_launch_phase("dispatch", LaunchPhase::MonitorBound)
        .map_err(|e| e.to_string())?;
    store
        .advance_launch_phase("dispatch", LaunchPhase::NodeStarted)
        .map_err(|e| e.to_string())?;
    let before_reopen = snapshot(&db)?;
    if !matches!(
        store.reopen_unstarted("dispatch"),
        Err(SpecialistError::InvalidTransition)
    ) {
        return Err("started dispatch reopened".into());
    }
    if snapshot(&db)? != before_reopen {
        return Err("rejected reopen changed snapshot".into());
    }
    store
        .ingest_request("task", "principal", b"request", now)
        .map_err(|e| e.to_string())?;
    store
        .immediate(|tx| noko_specialist::store::mark_capacity_wait_tx(tx, "task", 0, now))
        .map_err(|e| e.to_string())?;
    store
        .reopen_capacity_wait("task", 1, now)
        .map_err(|e| e.to_string())?;
    let before_capacity = snapshot(&db)?;
    if !matches!(
        store.reopen_capacity_wait("task", 1, now),
        Err(SpecialistError::TaskVersionConflict)
    ) {
        return Err("stale reopen accepted".into());
    }
    if snapshot(&db)? != before_capacity {
        return Err("stale capacity reopen changed snapshot".into());
    }
    Ok(())
}
