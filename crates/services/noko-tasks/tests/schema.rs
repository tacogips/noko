use noko_clock::SystemClock;
use noko_tasks::{SqliteTaskStore, TopicId};
use std::sync::Arc;

#[test]
fn reopen_preserves_user_version() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    let db = rusqlite::Connection::open(path).unwrap();
    let version: i64 = db
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .unwrap();
    assert_eq!(version, 13);
    for index in [
        "comments_by_item",
        "autonomous_tasks_by_topic",
        "autonomous_tasks_by_repo",
    ] {
        let count: i64 = db
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type='index' AND name=?1",
                [index],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 1, "{index}");
    }
}

#[test]
fn rejects_future_user_version() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.pragma_update(None, "user_version", 14).unwrap();
    drop(db);
    assert!(SqliteTaskStore::open(&path, Arc::new(SystemClock)).is_err());
}

#[test]
fn topic_id_validation() {
    for valid in [
        "topic:a",
        "topic:0",
        "topic:a-b",
        &format!("topic:{}", "a".repeat(63)),
    ] {
        assert!(TopicId::new(valid).is_ok(), "{valid}");
    }
    for invalid in [
        "topic:",
        "topic:-abc",
        "topic:A",
        "topic:a_b",
        "abc",
        &format!("topic:{}", "a".repeat(64)),
    ] {
        assert!(TopicId::new(invalid).is_err(), "{invalid}");
    }
}

#[test]
fn v1_migration_backfills_and_triggers_record_changes() {
    use noko_tasks::{KanbanStatus, TaskStore};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    // This is the v1 schema as stored on disk, without v2 tables or triggers.
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(r#"
        CREATE TABLE topics(topic_id TEXT PRIMARY KEY, config_json TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
        CREATE TABLE work_items(id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL, status TEXT NOT NULL, revision INTEGER NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
        CREATE TABLE work_item_edges(parent_id TEXT NOT NULL REFERENCES work_items(id), child_id TEXT NOT NULL REFERENCES work_items(id), is_primary INTEGER NOT NULL, position INTEGER NOT NULL, PRIMARY KEY(parent_id, child_id));
        CREATE UNIQUE INDEX one_primary_parent ON work_item_edges(child_id) WHERE is_primary = 1;
        CREATE TABLE comments(id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES work_items(id), parent_comment_id TEXT REFERENCES comments(id), body TEXT NOT NULL, created_at TEXT NOT NULL, promoted_item_id TEXT REFERENCES work_items(id));
        CREATE TABLE item_links(item_id TEXT NOT NULL REFERENCES work_items(id), link_kind TEXT NOT NULL CHECK(link_kind IN ('drone','note')), target_id TEXT NOT NULL, PRIMARY KEY(item_id, link_kind, target_id));
        INSERT INTO work_items VALUES ('00000000-0000-0000-0000-000000000001','"Task"','existing','"Todo"',0,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');
        INSERT INTO work_items VALUES ('00000000-0000-0000-0000-000000000003','"Topic"','legacy topic','"Todo"',0,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');
        INSERT INTO topics VALUES ('topic:fixture','{}','2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');
        INSERT INTO work_items VALUES ('00000000-0000-0000-0000-000000000002','"Folder"','parent','"Todo"',0,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');
        INSERT INTO work_item_edges VALUES ('00000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000001',1,0);
        INSERT INTO comments VALUES ('fixture-comment','00000000-0000-0000-0000-000000000001',NULL,'body','2026-01-01T00:00:00Z',NULL);
        INSERT INTO item_links VALUES ('00000000-0000-0000-0000-000000000001','note','fixture-note');
        PRAGMA user_version=1;
    "#).unwrap();
    drop(db);
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let db = rusqlite::Connection::open(&path).unwrap();
    let version: i64 = db
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .unwrap();
    assert_eq!(version, 13);
    for table in ["topics", "work_item_edges", "comments", "item_links"] {
        let count: i64 = db
            .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                row.get(0)
            })
            .unwrap();
        assert_eq!(count, 1, "{table} survives migration");
    }
    drop(db);
    let legacy_topic =
        noko_tasks::WorkItemId("00000000-0000-0000-0000-000000000003".parse().unwrap());
    assert_eq!(store.get_topic_config(&legacy_topic).unwrap(), None);
    store
        .set_topic_config(&legacy_topic, &TopicId::new("topic:fixture").unwrap())
        .unwrap();
    assert_eq!(
        store.get_topic_config(&legacy_topic).unwrap(),
        Some(TopicId::new("topic:fixture").unwrap())
    );
    let id = noko_tasks::WorkItemId("00000000-0000-0000-0000-000000000001".parse().unwrap());
    let item = store.get_item(&id).unwrap().unwrap();
    let changes = store.changes_since(0, 100).unwrap();
    assert!(
        changes
            .iter()
            .any(|change| change.entity_id == item.id.0.to_string() && change.op == "upsert")
    );
    assert!(changes.iter().any(|change| change.entity_kind == "topic"
        && change.entity_id == "topic:fixture"
        && change.op == "upsert"));
    assert!(changes.iter().any(|change| change.entity_kind == "item"
        && change.entity_id == "00000000-0000-0000-0000-000000000002"
        && change.op == "upsert"));
    let last = changes.last().unwrap().seq;
    store
        .set_status(&item.id, KanbanStatus::Done, item.revision)
        .unwrap();
    store.add_comment(&item.id, "comment", None).unwrap();
    store.link_note(&item.id, "note").unwrap();
    let changes = store.changes_since(last, 100).unwrap();
    assert_eq!(changes.len(), 3);
    assert!(
        changes
            .iter()
            .all(|change| change.entity_id == item.id.0.to_string() && change.op == "upsert")
    );
}

#[test]
fn change_log_triggers_cover_insert_update_and_delete() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    let db = rusqlite::Connection::open(path).unwrap();
    let cases = [
        (
            "INSERT INTO work_items(id,kind,title,status,revision,created_at,updated_at) VALUES ('a','\"Task\"','a','\"Todo\"',0,'now','now')",
            "item",
            "a",
            "upsert",
        ),
        (
            "UPDATE work_items SET title='b' WHERE id='a'",
            "item",
            "a",
            "upsert",
        ),
        (
            "INSERT INTO topics(topic_id,config_json,created_at,updated_at) VALUES ('topic:a','{}','now','now')",
            "topic",
            "topic:a",
            "upsert",
        ),
        (
            "UPDATE topics SET config_json='{\"x\":1}' WHERE topic_id='topic:a'",
            "topic",
            "topic:a",
            "upsert",
        ),
        (
            "DELETE FROM topics WHERE topic_id='topic:a'",
            "topic",
            "topic:a",
            "delete",
        ),
        (
            "INSERT INTO work_item_edges VALUES ('a','a',1,0)",
            "item",
            "a",
            "upsert",
        ),
        (
            "UPDATE work_item_edges SET position=1 WHERE child_id='a'",
            "item",
            "a",
            "upsert",
        ),
        (
            "DELETE FROM work_item_edges WHERE child_id='a'",
            "item",
            "a",
            "upsert",
        ),
        (
            "INSERT INTO comments VALUES ('c','a',NULL,'body','now',NULL)",
            "item",
            "a",
            "upsert",
        ),
        (
            "UPDATE comments SET body='new' WHERE id='c'",
            "item",
            "a",
            "upsert",
        ),
        ("DELETE FROM comments WHERE id='c'", "item", "a", "upsert"),
        (
            "INSERT INTO item_links VALUES ('a','note','n')",
            "item",
            "a",
            "upsert",
        ),
        (
            "UPDATE item_links SET target_id='m' WHERE item_id='a'",
            "item",
            "a",
            "upsert",
        ),
        (
            "DELETE FROM item_links WHERE item_id='a'",
            "item",
            "a",
            "upsert",
        ),
        ("DELETE FROM work_items WHERE id='a'", "item", "a", "delete"),
    ];
    for (sql, kind, id, op) in cases {
        let before: i64 = db
            .query_row("SELECT COALESCE(MAX(seq),0) FROM change_log", [], |r| {
                r.get(0)
            })
            .unwrap();
        db.execute(sql, []).unwrap();
        let change: (String, String, String) = db
            .query_row(
                "SELECT entity_kind,entity_id,op FROM change_log WHERE seq>?1",
                [before],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(change, (kind.into(), id.into(), op.into()), "{sql}");
    }
}

#[test]
fn v3_duplicate_anchors_are_deduplicated() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(r#"DROP TABLE review_submission_receipts; DROP TABLE topic_outbox_messages; DROP TABLE topic_outbox_fences; DROP TABLE integration_state; DROP TABLE dispatch_intents; DROP TABLE merge_intents; DROP TABLE autonomous_tasks;
DROP INDEX topic_anchor_unique;
ALTER TABLE topics DROP COLUMN revision;
INSERT INTO topics VALUES ('topic:dup','{}','2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');
INSERT INTO work_items VALUES ('00000000-0000-0000-0000-000000000001','"Topic"','old','"Todo"',0,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z','topic:dup');
INSERT INTO work_items VALUES ('00000000-0000-0000-0000-000000000002','"Topic"','new','"Todo"',0,'2026-01-02T00:00:00Z','2026-01-02T00:00:00Z','topic:dup');
PRAGMA user_version=3;"#).unwrap();
    drop(db);
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    use noko_tasks::TaskStore;
    let anchor = store
        .find_topic_item(&TopicId::new("topic:dup").unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(anchor.title, "old");
    let db = rusqlite::Connection::open(&path).unwrap();
    let count: i64 = db
        .query_row(
            "SELECT COUNT(*) FROM work_items WHERE topic_config_id='topic:dup'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn v5_migration_preserves_existing_items_and_adds_queue() {
    use noko_tasks::{CreateWorkItem, KanbanStatus, TaskStore, WorkItemKind};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let original = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "legacy".into(),
            parent: None,
            status: KanbanStatus::Todo,
        })
        .unwrap();
    drop(store);
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "DROP TABLE review_submission_receipts; DROP TABLE topic_outbox_messages; DROP TABLE topic_outbox_fences; DROP TABLE integration_state; DROP TABLE dispatch_intents; DROP TABLE merge_intents; DROP TABLE autonomous_tasks; PRAGMA user_version=5;",
    )
    .unwrap();
    drop(db);
    let migrated = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    assert_eq!(migrated.get_item(&original.id).unwrap(), Some(original));
    let db = rusqlite::Connection::open(path).unwrap();
    let version: i64 = db
        .pragma_query_value(None, "user_version", |r| r.get(0))
        .unwrap();
    assert_eq!(version, 13);
    let count: i64 = db
        .query_row("SELECT COUNT(*) FROM autonomous_tasks", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn migration_rewrites_legacy_review() {
    use noko_tasks::{KanbanStatus, TaskStore, WorkItemId};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(r#"DROP TABLE review_submission_receipts; DROP TABLE topic_outbox_messages; DROP TABLE topic_outbox_fences; DROP TABLE integration_state; DROP TABLE dispatch_intents; DROP TABLE merge_intents; ALTER TABLE autonomous_tasks DROP COLUMN reviewer; ALTER TABLE autonomous_tasks DROP COLUMN review_lease_until; ALTER TABLE autonomous_tasks DROP COLUMN approval_digest; ALTER TABLE autonomous_tasks DROP COLUMN discovery_excerpt; PRAGMA user_version=6;
        INSERT INTO work_items(id,kind,title,status,revision,created_at,updated_at) VALUES ('00000000-0000-0000-0000-000000000001','"Task"','legacy','"Review"',0,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');"#).unwrap();
    drop(db);
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let id = WorkItemId("00000000-0000-0000-0000-000000000001".parse().unwrap());
    assert_eq!(
        store.get_item(&id).unwrap().unwrap().status,
        KanbanStatus::PendingReview
    );
}

#[test]
fn indexes_are_added_to_a_version_13_database_without_changing_user_version() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "DROP INDEX comments_by_item; DROP INDEX autonomous_tasks_by_topic; DROP INDEX autonomous_tasks_by_repo;",
    )
    .unwrap();
    drop(db);
    drop(SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap());
    let db = rusqlite::Connection::open(&path).unwrap();
    let version: i64 = db
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .unwrap();
    assert_eq!(version, 13);
    let count: i64 = db
        .query_row(
            "SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ('comments_by_item','autonomous_tasks_by_topic','autonomous_tasks_by_repo')",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 3);
}
