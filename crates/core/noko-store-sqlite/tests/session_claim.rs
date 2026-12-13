#![cfg(unix)]
use chrono::Utc;
use noko_session::{
    ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, SessionStore,
    StepExecution,
};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::sync::{Arc, Barrier};

fn open(root: &std::path::Path) -> SqliteStore {
    SqliteStore::from_database(schema::open(root).unwrap())
}
fn snapshot() -> SessionSnapshot {
    let id = SessionId::new("claim-session").unwrap();
    let now = Utc::now();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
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
    }
}

#[test]
fn successor_creation_is_unique_across_connections_and_reopen() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let first = open(&path);
    let second = open(&path);
    let base = snapshot();
    let other_base = base.clone();
    let barrier = Arc::new(Barrier::new(2));
    let other_barrier = barrier.clone();
    let other = std::thread::spawn(move || {
        other_barrier.wait();
        second.immediate_transaction(|tx| noko_store_sqlite::session::create_new(tx, &other_base))
    });
    barrier.wait();
    let one = first.immediate_transaction(|tx| noko_store_sqlite::session::create_new(tx, &base));
    let two = other.join().unwrap();
    assert_ne!(one.is_ok(), two.is_ok());
    drop(first);
    let reopened = open(&path);
    assert_eq!(reopened.load(&base.session_id).unwrap(), base);
    assert!(
        reopened
            .immediate_transaction(|tx| noko_store_sqlite::session::create_new(tx, &base))
            .is_err()
    );
}
fn running(base: &SessionSnapshot, id: &ExecutionId) -> SessionSnapshot {
    let mut result = base.clone();
    result.status = SessionStatus::Running;
    result.current_step_id = Some(StepId::new("step").unwrap());
    result.executions.push(StepExecution {
        execution_id: id.clone(),
        step_id: StepId::new("step").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: Utc::now(),
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    result
}

#[test]
fn claimed_route_evidence_requires_the_exact_active_attempt() {
    use std::os::unix::fs::PermissionsExt;
    let artifact_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/d20-array-gather-fanout-claim");
    std::fs::create_dir_all(&artifact_root).unwrap();
    let dir = tempfile::tempdir_in(artifact_root).unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let store = open(&path);
    let base = snapshot();
    let execution = ExecutionId::new("execution").unwrap();
    let other = ExecutionId::new("other").unwrap();
    let active = running(&base, &execution);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "generation")
        .unwrap();
    assert!(
        store
            .record_claimed_direct_route(&base, "owner", "generation", &execution, "driver")
            .is_err()
    );
    attempt_proof::transfer(&store, &base, &active, "owner", "generation", &execution).unwrap();
    for (snapshot, owner, generation, attempt, identity) in [
        (&active, "foreign", "generation", &execution, "driver"),
        (&active, "owner", "stale", &execution, "driver"),
        (&active, "owner", "generation", &other, "driver"),
        (&base, "owner", "generation", &execution, "driver"),
        (&active, "owner", "generation", &execution, ""),
    ] {
        assert!(
            store
                .record_claimed_direct_route(snapshot, owner, generation, attempt, identity)
                .is_err()
        );
    }
    store
        .record_claimed_direct_route(&active, "owner", "generation", &execution, "driver")
        .unwrap();
    store
        .record_claimed_direct_route(&active, "owner", "generation", &execution, "driver")
        .unwrap();
    assert!(matches!(
        store.record_claimed_direct_route(&active, "owner", "generation", &execution, "other"),
        Err(noko_session::StoreError::InvocationConflict)
    ));
    drop(store);
    assert!(
        open(&path)
            .direct_route_history_matches(&base.session_id, "owner", &[execution], "driver")
            .unwrap()
    );
}

#[test]
fn execution_route_replay_is_idempotent_and_fences_conflicts() {
    use std::os::unix::fs::PermissionsExt;
    let artifact_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/d20-array-gather-route-replay");
    std::fs::create_dir_all(&artifact_root).unwrap();
    let dir = tempfile::tempdir_in(artifact_root).unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = open(&dir.path().canonicalize().unwrap());
    let base = snapshot();
    let execution = ExecutionId::new("execution").unwrap();
    let active = running(&base, &execution);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "generation")
        .unwrap();
    attempt_proof::transfer(&store, &base, &active, "owner", "generation", &execution).unwrap();
    store
        .record_execution_route(&base.session_id, "owner", &execution, None)
        .unwrap();
    store
        .record_execution_route(&base.session_id, "owner", &execution, None)
        .unwrap();
    assert!(matches!(
        store.record_execution_route(&base.session_id, "owner", &execution, Some("driver")),
        Err(noko_session::StoreError::InvocationConflict)
    ));
    assert!(matches!(
        store.record_execution_route(&base.session_id, "foreign", &execution, None),
        Err(noko_session::StoreError::InvocationConflict)
    ));
    drop(store);
    let reopened = open(&dir.path().canonicalize().unwrap());
    reopened
        .record_execution_route(&base.session_id, "owner", &execution, None)
        .unwrap();
    assert!(matches!(
        reopened.record_execution_route(&base.session_id, "owner", &execution, Some("driver")),
        Err(noko_session::StoreError::InvocationConflict)
    ));
}
#[test]
fn claimed_route_capability_denies_a_fenced_generation() {
    use noko_session::ClaimedSessionStore;
    use std::os::unix::fs::PermissionsExt;
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/d20-array-gather-trusted-route-witness");
    std::fs::create_dir_all(&root).unwrap();
    let dir = tempfile::tempdir_in(root).unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = open(&dir.path().canonicalize().unwrap());
    let base = snapshot();
    let execution = ExecutionId::new("execution").unwrap();
    let active = running(&base, &execution);
    attempt_proof::create_claimed(&store, &base, "owner", "workflow", &json!({}), "generation")
        .unwrap();
    let claim = attempt_proof::ClaimedStore::bind(&store, &base, "owner", "generation").unwrap();
    claim.transfer_claimed(&base, &active, &execution).unwrap();
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &base.session_id))
        .unwrap();
    assert!(claim.record_route(&active, &execution, "driver").is_err());
    assert!(
        !store
            .direct_route_history_matches(&base.session_id, "owner", &[execution], "driver")
            .unwrap()
    );
}

#[test]
fn two_connections_compete_and_reopen_preserves_exact_transfer() {
    let dir = tempfile::tempdir().unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let first = open(&path);
    let base = snapshot();
    let admission = json!({"version": 1});
    attempt_proof::create_claimed(&first, &base, "owner", "workflow", &admission, "initial")
        .unwrap();
    attempt_proof::release_reserved(&first, &base.session_id, "owner", "initial").unwrap();
    assert!(
        first
            .reserve_attempt_proof(
                &base.session_id,
                "owner",
                &ExecutionId::new("legacy").unwrap()
            )
            .is_err()
    );
    let second = open(&path);
    let barrier = Arc::new(Barrier::new(2));
    let other_barrier = barrier.clone();
    let other_base = base.clone();
    let other_admission = admission.clone();
    let other = std::thread::spawn(move || {
        other_barrier.wait();
        attempt_proof::claim(
            &second,
            &other_base,
            "owner",
            "workflow",
            Some(&other_admission),
            "second",
        )
    });
    barrier.wait();
    let one = attempt_proof::claim(
        &first,
        &base,
        "owner",
        "workflow",
        Some(&admission),
        "first",
    );
    let two = other.join().unwrap();
    assert_ne!(one.is_ok(), two.is_ok());
    let winner = if one.is_ok() { "first" } else { "second" };
    let execution = ExecutionId::new("execution").unwrap();
    let next = running(&base, &execution);
    assert!(attempt_proof::transfer(&first, &base, &next, "owner", "initial", &execution).is_err());
    assert!(attempt_proof::transfer(&first, &base, &next, "foreign", winner, &execution).is_err());
    attempt_proof::transfer(&first, &base, &next, "owner", winner, &execution).unwrap();
    assert!(
        first
            .settle_attempt_proof(&base.session_id, "owner", &execution)
            .is_err()
    );
    assert!(
        first
            .reserve_attempt_proof(
                &base.session_id,
                "owner",
                &ExecutionId::new("other").unwrap()
            )
            .is_err()
    );
    assert!(attempt_proof::transfer(&first, &base, &next, "owner", winner, &execution).is_err());
    assert!(attempt_proof::release_reserved(&first, &base.session_id, "owner", winner).is_err());
    drop(first);
    let reopened = open(&path);
    assert_eq!(reopened.load(&base.session_id).unwrap(), next);
    assert!(
        attempt_proof::claim(
            &reopened,
            &next,
            "owner",
            "workflow",
            Some(&admission),
            "third"
        )
        .is_err()
    );
}

#[test]
fn stale_admission_and_failed_transfer_leave_reservation_intact() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let first = open(&path);
    let base = snapshot();
    let admission = json!({"version": 1});
    attempt_proof::create_claimed(&first, &base, "owner", "workflow", &admission, "one").unwrap();
    attempt_proof::release_reserved(&first, &base.session_id, "owner", "one").unwrap();
    let mut stale = base.clone();
    stale.variables = json!({"changed": true});
    assert!(
        attempt_proof::claim(&first, &stale, "owner", "workflow", Some(&admission), "two").is_err()
    );
    assert!(
        attempt_proof::claim(
            &first,
            &base,
            "owner",
            "workflow",
            Some(&json!({"version": 2})),
            "two"
        )
        .is_err()
    );
    assert!(
        attempt_proof::claim(&first, &base, "owner", "workflow", Some(&admission), "one").is_err()
    );
    attempt_proof::claim(&first, &base, "owner", "workflow", Some(&admission), "two").unwrap();
    drop(first);
    let reopened = open(&path);
    let existing = ExecutionId::new("existing").unwrap();
    assert!(
        reopened
            .reserve_attempt_proof(&base.session_id, "owner", &existing)
            .is_err()
    );
    let next_id = ExecutionId::new("next").unwrap();
    assert!(
        attempt_proof::transfer(
            &reopened,
            &base,
            &running(&base, &next_id),
            "owner",
            "stale",
            &next_id
        )
        .is_err()
    );
    assert_eq!(reopened.load(&base.session_id).unwrap(), base);
    attempt_proof::release_reserved(&reopened, &base.session_id, "owner", "two").unwrap();
}

#[test]
fn generation_fences_settlement_and_publication_after_reopen() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let store = open(&path);
    let base = snapshot();
    attempt_proof::create_claimed(
        &store,
        &base,
        "owner",
        "workflow",
        &json!({"version":1}),
        "generation",
    )
    .unwrap();
    use noko_session::ClaimedSessionStore;
    assert!(attempt_proof::ClaimedStore::bind(&store, &base, "owner", "stale").is_err());
    let claimed = attempt_proof::ClaimedStore::bind(&store, &base, "owner", "generation").unwrap();
    let id = ExecutionId::new("execution").unwrap();
    let active = running(&base, &id);
    claimed.transfer_claimed(&base, &active, &id).unwrap();
    let mut staged = active.clone();
    staged.executions[0].accepted_output = Some(json!({"ok": true}));
    staged.executions[0].set_pending_route_publication(json!({"route": "next"}));
    assert!(
        attempt_proof::settle_claimed(&store, &active, &staged, "owner", "stale", &id).is_err()
    );
    assert!(
        attempt_proof::finish_claimed_attempt(
            &store,
            &active,
            &staged,
            "owner",
            "generation",
            &id,
            false
        )
        .is_err()
    );
    assert_eq!(store.load(&base.session_id).unwrap(), active);
    attempt_proof::settle_claimed(&store, &active, &staged, "owner", "generation", &id).unwrap();
    drop(store);
    let reopened = open(&path);
    let mut published = staged.clone();
    published.executions[0].status = ExecutionStatus::Completed;
    assert!(
        attempt_proof::finish_claimed_attempt(
            &reopened, &staged, &published, "owner", "stale", &id, false
        )
        .is_err()
    );
    assert!(
        attempt_proof::save_claimed(&reopened, &active, &published, "owner", "generation").is_err()
    );
    attempt_proof::finish_claimed_attempt(
        &reopened,
        &staged,
        &published,
        "owner",
        "generation",
        &id,
        false,
    )
    .unwrap();
    assert!(
        attempt_proof::finish_claimed_attempt(
            &reopened,
            &staged,
            &published,
            "owner",
            "generation",
            &id,
            false
        )
        .is_err()
    );
    let claimed =
        attempt_proof::ClaimedStore::bind(&reopened, &published, "owner", "generation").unwrap();
    assert!(claimed.release_claimed(&published, &published).is_err());
    let mut terminal = published.clone();
    terminal.status = SessionStatus::Completed;
    claimed.release_claimed(&published, &terminal).unwrap();
    assert!(
        attempt_proof::save_claimed(&reopened, &published, &published, "owner", "generation")
            .is_err()
    );
}

#[test]
fn review_stage_and_settlement_share_the_generation_transaction() {
    use noko_session::ReviewPublisher;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = open(&dir.path().canonicalize().unwrap());
    let base = snapshot();
    attempt_proof::create_claimed(
        &store,
        &base,
        "owner",
        "workflow",
        &json!({"version":1}),
        "generation",
    )
    .unwrap();
    let id = ExecutionId::new("execution").unwrap();
    let active = running(&base, &id);
    attempt_proof::transfer(&store, &base, &active, "owner", "generation", &id).unwrap();
    let mut staged = active.clone();
    staged.executions[0].accepted_output = Some(json!({"ok": true}));
    assert!(
        attempt_proof::settle_claimed_review(&store, &active, &staged, "owner", "generation", &id)
            .is_err()
    );
    assert_eq!(store.load(&base.session_id).unwrap(), active);
    staged.executions[0].set_pending_route_publication(json!({"route": "next"}));
    assert!(
        attempt_proof::settle_claimed_review(&store, &active, &staged, "owner", "stale", &id)
            .is_err()
    );
    attempt_proof::settle_claimed_review(&store, &active, &staged, "owner", "generation", &id)
        .unwrap();
    assert!(store.check_review_stage(&staged, &id).unwrap());
    assert!(
        attempt_proof::settle_claimed_review(&store, &active, &staged, "owner", "generation", &id)
            .is_err()
    );
}

#[test]
fn suspended_claim_release_is_atomic_and_survives_reopen() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let store = open(&path);
    let created = snapshot();
    let mut active = created.clone();
    active.status = SessionStatus::Running;
    let admission = json!({"version": 1});
    attempt_proof::create_claimed(
        &store,
        &created,
        "owner",
        "workflow",
        &admission,
        "generation",
    )
    .unwrap();
    attempt_proof::save_claimed(&store, &created, &active, "owner", "generation").unwrap();
    let mut suspended = active.clone();
    suspended.status = SessionStatus::Suspended;
    let failed = store.immediate_transaction(|tx| {
        noko_store_sqlite::session::save(tx, &suspended)?;
        attempt_proof::release_claimed_in_transaction(tx, &suspended, &suspended, "owner", "stale")
    });
    assert!(failed.is_err());
    assert_eq!(store.load(&active.session_id).unwrap(), active);
    store
        .immediate_transaction(|tx| {
            noko_store_sqlite::session::save(tx, &suspended)?;
            attempt_proof::release_claimed_in_transaction(
                tx,
                &suspended,
                &suspended,
                "owner",
                "generation",
            )
        })
        .unwrap();
    drop(store);
    let reopened = open(&path);
    assert_eq!(reopened.load(&active.session_id).unwrap(), suspended);
    assert!(
        attempt_proof::save_claimed(&reopened, &suspended, &suspended, "owner", "generation")
            .is_err()
    );
    attempt_proof::claim(
        &reopened,
        &suspended,
        "owner",
        "workflow",
        Some(&admission),
        "successor",
    )
    .unwrap();
}

#[test]
fn review_stage_legacy_order_survives_reopen_and_retry() {
    use noko_session::ReviewPublisher;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let store = open(&path);
    let base = snapshot();
    let id = ExecutionId::new("legacy-review").unwrap();
    let mut stage = running(&base, &id);
    stage.executions[0].started_at = "2020-01-01T00:00:00Z".parse().unwrap();
    stage.executions[0].input_snapshot = json!({"label": "alpha", "b": 2, "a": 1});
    stage.executions[0].accepted_output = Some(json!({"ok": true}));
    stage.executions[0].set_pending_route_publication(json!({"route": "next"}));
    assert!(!store.check_review_stage(&stage, &id).unwrap());
    store.save_review_stage(&stage, &id).unwrap();
    let canonical = store.transaction(|tx| {
        tx.connection().query_row("SELECT execution_json FROM workflow_review_stages WHERE session_id=?1 AND execution_id=?2", noko_sqlitex::turso::params![base.session_id.as_str(), id.as_str()], |row| row.get::<_, String>(0)).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
    }).unwrap();
    assert!(canonical.contains(r#""inputSnapshot":{"a":1,"b":2,"label":"alpha"}"#));
    let expected = r#"{"executionId":"legacy-review","stepId":"step","nodeId":"node","attempt":1,"status":"running","failureKind":null,"failureReason":null,"inputSnapshot":{"a":1,"b":2,"label":"alpha"},"acceptedOutput":{"ok":true},"outputDigest":null,"startedAt":"2020-01-01T00:00:00Z","completedAt":null,"tokens":0,"cost":0,"durationMs":0,"backend":null,"metadata":{"pendingRoutePublication":{"route":"next"}}}"#;
    let legacy = r#"{"executionId":"legacy-review","stepId":"step","nodeId":"node","attempt":1,"status":"running","failureKind":null,"failureReason":null,"inputSnapshot":{"b":2,"a":1,"label":"alpha"},"acceptedOutput":{"ok":true},"outputDigest":null,"startedAt":"2020-01-01T00:00:00Z","completedAt":null,"tokens":0,"cost":0,"durationMs":0,"backend":null,"metadata":{"pendingRoutePublication":{"route":"next"}}}"#;
    assert_eq!(canonical, expected);
    let replace_row = |store: &SqliteStore, text: &str| {
        store.transaction(|tx| {
            tx.connection().execute("UPDATE workflow_review_stages SET execution_json=?3 WHERE session_id=?1 AND execution_id=?2", noko_sqlitex::turso::params![base.session_id.as_str(), id.as_str(), text]).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).unwrap();
    };
    replace_row(&store, legacy);
    drop(store);
    let reopened = open(&path);
    assert!(reopened.check_review_stage(&stage, &id).unwrap());
    reopened.save_review_stage(&stage, &id).unwrap();
    let actual = reopened.transaction(|tx| {
        tx.connection().query_row("SELECT execution_json FROM workflow_review_stages WHERE session_id=?1 AND execution_id=?2", noko_sqlitex::turso::params![base.session_id.as_str(), id.as_str()], |row| row.get::<_, String>(0)).map_err(|e| noko_session::StoreError::Backend(e.to_string()))
    }).unwrap();
    assert_eq!(actual, legacy);
    for bad in [
        "invalid".to_owned(),
        canonical.replace(r#""executionId":"legacy-review","#, ""),
        canonical.replacen('{', r#"{"extra":0,"#, 1),
        canonical.replacen('{', r#"{"executionId":"legacy-review","#, 1),
        canonical.replace(r#""a":1"#, r#""a":1,"a":1"#),
        canonical.replace(
            r#""executionId":"legacy-review","stepId":"step"#,
            r#""stepId":"step","executionId":"legacy-review"#,
        ),
        canonical.replace(r#""a":1"#, r#""a":3"#),
        canonical.replace(r#""inputSnapshot":{"#, r#""inputSnapshot": {"#),
        canonical.replace(r#""a":1"#, r#""a":1.0"#),
        canonical.replace(r#""label":"alpha"#, r#""label":"\u0061lpha"#),
    ] {
        assert_ne!(bad, canonical);
        replace_row(&reopened, &bad);
        assert!(!reopened.check_review_stage(&stage, &id).unwrap());
        assert!(reopened.save_review_stage(&stage, &id).is_err());
    }
}
