#![cfg(unix)]

use chrono::{TimeZone, Utc};
use noko_routine::{OverlapSettings, RoutineFilter, RoutineRecord, RoutineStatus};
use noko_session::store::StoreError;
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, routine, schema};
use std::{os::unix::fs::PermissionsExt, path::Path};

fn store(root: &Path) -> SqliteStore {
    SqliteStore::from_database(schema::open(&root.canonicalize().unwrap()).unwrap())
}

fn record(id: &str) -> RoutineRecord {
    let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
    RoutineRecord {
        id: id.into(),
        name: "Example".into(),
        task: "Do work".into(),
        schedule: "0 * * * *".into(),
        workflow: "example".into(),
        bot_id: None,
        remote: None,
        completion_criteria: None,
        timezone: None,
        deactivate_workflow_on_completion: false,
        overlap: None,
        instruction: None,
        status: RoutineStatus::Active,
        completed_at: None,
        completion_note: None,
        last_run_at: None,
        run_count: 0,
        created_at: now,
        updated_at: now,
    }
}

#[test]
fn owner_filter_precedes_limit() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = store(root.path());
    store
        .immediate_transaction(|tx| {
            routine::create(tx, &record("0-unowned"))?;
            routine::create_with_owner(tx, &record("a-foreign"), "a")?;
            routine::create_with_owner(tx, &record("b-owned"), "b")
        })
        .unwrap();
    let filter = RoutineFilter {
        limit: Some(1),
        ..RoutineFilter::default()
    };
    assert_eq!(
        store
            .transaction(|tx| routine::list_owned(tx, &filter, Some("b")))
            .unwrap(),
        vec![record("b-owned")]
    );
    assert_eq!(
        store
            .transaction(|tx| routine::list_owned(tx, &filter, None))
            .unwrap(),
        vec![record("0-unowned")]
    );
}

#[test]
fn disk_reopen_updates_filters_and_deletes() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut first = record("one");
    {
        let store = store(root.path());
        store
            .immediate_transaction(|tx| routine::create(tx, &first))
            .unwrap();
        assert!(
            store
                .immediate_transaction(|tx| routine::create(tx, &first))
                .is_err()
        );
        store
            .immediate_transaction(|tx| routine::create(tx, &record("two")))
            .unwrap();
    }
    {
        let store = store(root.path());
        assert_eq!(
            store.transaction(|tx| routine::get(tx, "one")).unwrap(),
            Some(first.clone())
        );
        first.status = RoutineStatus::Completed;
        first.run_count = 2;
        assert!(
            store
                .immediate_transaction(|tx| routine::update(tx, &first))
                .unwrap()
        );
        let filter = RoutineFilter {
            status: Some(RoutineStatus::Active),
            workflow: None,
            limit: Some(1),
        };
        assert_eq!(
            store.transaction(|tx| routine::list(tx, &filter)).unwrap(),
            vec![record("two")]
        );
        assert!(
            store
                .transaction(|tx| routine::list(
                    tx,
                    &RoutineFilter {
                        status: None,
                        workflow: None,
                        limit: Some(0)
                    }
                ))
                .is_err()
        );
    }
    {
        let store = store(root.path());
        assert_eq!(
            store.transaction(|tx| routine::get(tx, "one")).unwrap(),
            Some(first)
        );
        assert!(
            store
                .immediate_transaction(|tx| routine::delete(tx, "one"))
                .unwrap()
        );
        assert!(
            !store
                .immediate_transaction(|tx| routine::delete(tx, "one"))
                .unwrap()
        );
    }
    assert!(
        store(root.path())
            .transaction(|tx| routine::get(tx, "one"))
            .unwrap()
            .is_none()
    );
}

#[test]
fn failed_mutations_and_transactions_do_not_change_records() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = store(root.path());
    let original = record("one");
    store
        .immediate_transaction(|tx| routine::create(tx, &original))
        .unwrap();
    let mut invalid = original.clone();
    invalid.overlap = Some(OverlapSettings {
        policy: None,
        max_queued_runs: Some(0),
        max_concurrent_runs: None,
    });
    assert!(
        store
            .immediate_transaction(|tx| routine::update(tx, &invalid))
            .is_err()
    );
    let rollback: Result<(), StoreError> = store.immediate_transaction(|tx| {
        routine::delete(tx, "one")?;
        Err(StoreError::Backend("refused".into()))
    });
    assert!(rollback.is_err());
    assert_eq!(
        store.transaction(|tx| routine::get(tx, "one")).unwrap(),
        Some(original)
    );
}

#[test]
fn legacy_record_and_filters_survive_additive_schema_reopen() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut candidate = record("b-selected");
    candidate.workflow = "wanted".into();
    let mut legacy = serde_json::to_value(&candidate).unwrap();
    let fields = legacy.as_object_mut().unwrap();
    fields.remove("completed_at");
    fields.remove("completion_note");
    {
        let store = store(root.path());
        store
            .immediate_transaction(|tx| {
                // Simulate the previous table and rows at the existing schema generation.
                tx.connection()
                    .execute_batch(
                        "DROP INDEX routines_status_id; DROP INDEX routines_workflow_id;",
                    )
                    .unwrap();
                tx.connection()
                    .execute(
                        "INSERT INTO routines (id, record) VALUES (?1, ?2)",
                        params![&candidate.id, legacy.to_string()],
                    )
                    .unwrap();
                // These deliberately incomplete records would fail the Rust decoder.
                for (id, json) in [
                    ("a-unmatched", r#"{"workflow":"other","status":"active"}"#),
                    (
                        "aa-disabled",
                        r#"{"workflow":"wanted","status":"disabled"}"#,
                    ),
                    ("c-over-limit", r#"{"workflow":"wanted","status":"active"}"#),
                ] {
                    tx.connection()
                        .execute(
                            "INSERT INTO routines (id, record) VALUES (?1, ?2)",
                            params![id, json],
                        )
                        .unwrap();
                }
                Ok(())
            })
            .unwrap();
    }
    let store = store(root.path());
    let filter = RoutineFilter {
        status: Some(RoutineStatus::Active),
        workflow: Some("wanted".into()),
        limit: Some(1),
    };
    let selected = store.transaction(|tx| {
        let indexes: i64 = tx.connection().query_row(
            "SELECT count(*) FROM sqlite_schema WHERE name IN ('routines_status_id', 'routines_workflow_id')",
            [],
            |row| row.get(0),
        ).unwrap();
        assert_eq!(indexes, 2);
        routine::list(tx, &filter)
    }).unwrap();
    assert_eq!(selected, vec![candidate]);
}

#[test]
fn finished_runs_are_durable_and_keep_the_latest_completion() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let original = record("one");
    let earlier = Utc.timestamp_opt(1_700_000_010, 0).single().unwrap();
    let later = Utc.timestamp_opt(1_700_000_020, 0).single().unwrap();
    {
        let store = store(root.path());
        store
            .immediate_transaction(|tx| routine::create(tx, &original))
            .unwrap();
        assert_eq!(
            store
                .record_routine_run_completion("one", later)
                .unwrap()
                .unwrap()
                .run_count,
            1
        );
        assert!(
            store
                .record_routine_run_completion("absent", later)
                .unwrap()
                .is_none()
        );
    }
    {
        let store = store(root.path());
        store
            .record_routine_run_completion("one", earlier)
            .unwrap()
            .unwrap();
    }
    let saved = store(root.path())
        .transaction(|tx| routine::get(tx, "one"))
        .unwrap()
        .unwrap();
    assert_eq!(
        saved,
        RoutineRecord {
            last_run_at: Some(later),
            run_count: 2,
            updated_at: later,
            ..original
        }
    );
}

#[test]
fn origin_survives_domain_updates_and_reopen() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let origin = serde_json::json!({"source":"synthetic","nested":{"n":1}});
    let mut value = record("origin");
    {
        let store = store(root.path());
        store
            .immediate_transaction(|tx| routine::create_with_origin(tx, &value, Some(&origin)))
            .unwrap();
        value.status = RoutineStatus::Disabled;
        store
            .immediate_transaction(|tx| routine::update(tx, &value))
            .unwrap();
        store
            .record_routine_run_completion(
                "origin",
                Utc.timestamp_opt(1_700_000_010, 0).single().unwrap(),
            )
            .unwrap();
    }
    let reopened = store(root.path());
    assert_eq!(
        reopened
            .transaction(|tx| routine::origin(tx, "origin"))
            .unwrap(),
        Some(origin)
    );
    assert_eq!(
        reopened
            .transaction(|tx| routine::get(tx, "origin"))
            .unwrap()
            .unwrap()
            .run_count,
        1
    );
}

#[test]
fn bounded_reads_enforce_individual_and_aggregate_limits() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = store(root.path());
    let mut first = record("first");
    first.task = "x".repeat(2048);
    let mut second = record("second");
    second.task = "y".repeat(2048);
    let origin = serde_json::json!({"kind":"synthetic"});
    store
        .immediate_transaction(|tx| {
            routine::create_with_origin(tx, &first, Some(&origin))?;
            routine::create(tx, &second)
        })
        .unwrap();
    assert!(
        store
            .transaction(|tx| routine::get_with_origin_bounded(tx, "first", 1000))
            .is_err()
    );
    let loaded = store
        .transaction(|tx| routine::get_with_origin_bounded(tx, "first", 4000))
        .unwrap()
        .unwrap();
    assert_eq!(loaded, (first, Some(origin)));
    assert!(
        store
            .transaction(|tx| routine::list_with_origin_bounded(
                tx,
                &RoutineFilter::default(),
                4000
            ))
            .is_err()
    );
    assert_eq!(
        store
            .transaction(|tx| routine::list_with_origin_bounded(
                tx,
                &RoutineFilter::default(),
                8000
            ))
            .unwrap()
            .len(),
        2
    );
}
