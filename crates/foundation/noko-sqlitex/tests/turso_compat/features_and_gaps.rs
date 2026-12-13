//! Compatibility matrix Rows 9, 11-16, 18-21: external SQLite 3 fixtures, triggers, STRICT/WITHOUT ROWID,
//! generated columns, JSON/JSONB byte-length guards, NFC columns, hooks/authorizer absence,
//! VACUUM/auto_vacuum/locking_mode, cancellation/busy handler, sync API/BoundIo, and misc SQL idioms.
use crate::support::{
    FaultIo, FaultPlan, checkpoint_truncate, exec, exec_batch, open_db, open_ro_nofollow,
    open_rw_nofollow, query_i64, query_rows, query_rows_bound, query_string,
};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use turso::core::{Connection, Database, DatabaseOpts, LimboError, OpenFlags, Value};

fn workspace_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("workspace root")
        .to_path_buf()
}

/// Matrix Row 9: Turso ReadOnly reads genuine SQLite 3 files (DELETE mode + uncheckpointed WAL mode)
/// without mutating them.
#[test]
fn read_external_sqlite3_delete_and_uncheckpointed_wal_fixtures() {
    let fixture_dir = workspace_root().join("testdata/turso_compat");

    // 1. DELETE-mode usernoted fixture
    let del_path = fixture_dir.join("sqlite3_delete_usernoted.sqlite");
    let del_before = fs::read(&del_path).unwrap();
    {
        let (_db, conn) = open_ro_nofollow(&del_path, OpenFlags::ReadOnly).unwrap();
        let rows = query_rows(&conn, "SELECT rec_id, data FROM record ORDER BY rec_id").unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(
            rows[0][1],
            Value::from_blob(b"bplist00\x01\x02hello".to_vec())
        );
        assert_eq!(
            rows[1][1],
            Value::from_blob(b"bplist00\x03\x04world".to_vec())
        );
    }
    assert_eq!(fs::read(&del_path).unwrap(), del_before);

    // 2. Uncheckpointed WAL-mode Apple Mail fixture (4-table JOIN/LEFT JOIN/COALESCE/ROWID)
    let wal_db = fixture_dir.join("sqlite3_wal_apple_mail.sqlite");
    let wal_sidecar = fixture_dir.join("sqlite3_wal_apple_mail.sqlite-wal");
    let main_before = fs::read(&wal_db).unwrap();
    let wal_before = fs::read(&wal_sidecar).unwrap();
    assert!(!wal_before.is_empty());
    {
        let (_db, conn) =
            open_ro_nofollow(&wal_db, OpenFlags::ReadOnly | OpenFlags::NoLock).unwrap();
        let rows = query_rows(
            &conn,
            "SELECT m.ROWID, mb.url, COALESCE(s.subject, ''), COALESCE(a.address, '')
             FROM messages m
             JOIN mailboxes mb ON mb.ROWID = m.mailbox
             LEFT JOIN subjects s ON s.ROWID = m.subject
             LEFT JOIN addresses a ON a.ROWID = m.sender
             ORDER BY m.date_received DESC
             LIMIT 10 OFFSET 0",
        )
        .unwrap();
        assert_eq!(rows.len(), 2);
        // Row 101 lives ONLY in the uncheckpointed SQLite 3 -wal!
        assert_eq!(rows[0][0], Value::from_i64(101));
        assert_eq!(rows[0][2], Value::build_text("Uncheckpointed WAL"));
        assert_eq!(rows[0][3], Value::build_text(""));
        assert_eq!(rows[1][0], Value::from_i64(100));
        assert_eq!(rows[1][2], Value::build_text("Hello Turso"));
        assert_eq!(rows[1][3], Value::build_text("alice@example.test"));
    }
    assert_eq!(fs::read(&wal_db).unwrap(), main_before);
    assert_eq!(fs::read(&wal_sidecar).unwrap(), wal_before);
}

/// Matrix Row 11: Table triggers (`BEFORE`/`AFTER`, `WHEN EXISTS`, `RAISE(ABORT/FAIL)`) pass;
/// `INSTEAD OF` view triggers fail with `ParseError`.
#[test]
fn triggers_table_pass_and_instead_of_unsupported() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row11.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();

    exec_batch(
        &conn,
        "CREATE TABLE items (id INTEGER PRIMARY KEY, val TEXT);
         CREATE TABLE audit (msg TEXT);
         CREATE TABLE guard (blocked INTEGER);
         INSERT INTO guard VALUES (1);
         CREATE TRIGGER tr_after AFTER INSERT ON items BEGIN
             INSERT INTO audit VALUES ('ins:' || NEW.val);
         END;
         CREATE TRIGGER tr_before_abort BEFORE INSERT ON items
         WHEN EXISTS (SELECT 1 FROM guard WHERE blocked = 1) AND NEW.val = 'bad_abort'
         BEGIN
             SELECT RAISE(ABORT, 'blocked-abort');
         END;
         CREATE TRIGGER tr_before_fail BEFORE UPDATE ON items
         WHEN NEW.val = 'bad_fail'
         BEGIN
             SELECT RAISE(FAIL, 'blocked-fail');
         END;",
    )
    .unwrap();

    exec(&conn, "INSERT INTO items VALUES (1, 'ok')").unwrap();
    assert_eq!(
        query_string(&conn, "SELECT msg FROM audit").unwrap(),
        "ins:ok"
    );

    let e1 = exec(&conn, "INSERT INTO items VALUES (2, 'bad_abort')").unwrap_err();
    assert!(format!("{e1}").contains("blocked-abort"));
    let e2 = exec(&conn, "UPDATE items SET val = 'bad_fail' WHERE id = 1").unwrap_err();
    assert!(format!("{e2}").contains("blocked-fail"));

    exec(&conn, "CREATE VIEW v_items AS SELECT id, val FROM items").unwrap();
    let e3 = exec(
        &conn,
        "CREATE TRIGGER tr_instead INSTEAD OF INSERT ON v_items BEGIN INSERT INTO items VALUES (NEW.id, NEW.val); END;",
    )
    .unwrap_err();
    assert!(
        matches!(e3, LimboError::ParseError(_)),
        "expected ParseError, got {e3:?}"
    );
}

/// Matrix Row 12: `STRICT` passes without flags; `WITHOUT ROWID` fails without flag and rejects
/// `CREATE INDEX` even with flag; greenfield rowid `workflows` DDL passes without experimental flags.
#[test]
fn strict_tables_pass_without_rowid_index_gap_and_workflows_ddl() {
    let dir = tempfile::tempdir().unwrap();

    // 1. STRICT passes without flags; WITHOUT ROWID fails without flag.
    let db1 = dir.path().join("row12_default.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&db1, DatabaseOpts::new()).unwrap();
        exec(
            &conn,
            "CREATE TABLE st (id INTEGER PRIMARY KEY, name TEXT NOT NULL) STRICT",
        )
        .unwrap();
        exec(&conn, "INSERT INTO st VALUES (1, 'a')").unwrap();
        assert!(exec(&conn, "INSERT INTO st VALUES ('not-an-int', 'b')").is_err());

        let err = exec(&conn, "CREATE TABLE wr (k TEXT PRIMARY KEY) WITHOUT ROWID").unwrap_err();
        assert!(
            matches!(err, LimboError::ParseError(_)),
            "expected ParseError, got {err:?}"
        );
    }

    // 2. With experimental_without_rowid, CREATE INDEX on WITHOUT ROWID table is rejected.
    let db2 = dir.path().join("row12_wr.sqlite");
    {
        let (_db, conn) =
            open_rw_nofollow(&db2, DatabaseOpts::new().with_without_rowid(true)).unwrap();
        exec(
            &conn,
            "CREATE TABLE wr (k TEXT PRIMARY KEY, owner TEXT) WITHOUT ROWID",
        )
        .unwrap();
        let err = exec(&conn, "CREATE INDEX idx_wr_owner ON wr(owner)").unwrap_err();
        assert!(
            format!("{err}").contains("WITHOUT ROWID") || matches!(err, LimboError::ParseError(_)),
            "expected WITHOUT ROWID index error, got {err:?}"
        );
    }

    // 3. Greenfield rowid workflows DDL (preserving CHECK GLOB, CAST AS BLOB, instr(X'00'),
    //    json_valid, json_type, partial index, ON DELETE CASCADE, TEMP tables) passes cleanly.
    let db3 = dir.path().join("row12_workflows.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&db3, DatabaseOpts::new()).unwrap();
        exec_batch(
            &conn,
            r#"PRAGMA foreign_keys = ON;
               CREATE TABLE workflows (
                   id TEXT PRIMARY KEY NOT NULL CHECK (
                       length(id) > 0 AND length(id) <= 128
                       AND length(CAST(id AS BLOB)) = length(id)
                       AND instr(CAST(id AS BLOB), X'00') = 0
                       AND substr(id, 1, 1) GLOB '[A-Za-z0-9]'
                       AND id NOT GLOB '*[^A-Za-z0-9._-]*'
                       AND instr(id, '..') = 0
                   ),
                   definition_json TEXT NOT NULL CHECK (
                       length(definition_json) >= 2
                       AND json_valid(definition_json) = 1
                       AND json_type(definition_json) = 'object'
                   ),
                   source_kind TEXT NOT NULL CHECK (source_kind IN ('user', 'package')),
                   source_scope TEXT,
                   source_store_root TEXT,
                   source_package TEXT
               );
               CREATE INDEX idx_workflows_package_owner
                   ON workflows(source_scope, source_store_root, source_package)
                   WHERE source_kind = 'package';
               CREATE TABLE workflow_assets (
                   workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
                   relative_path TEXT NOT NULL,
                   PRIMARY KEY (workflow_id, relative_path)
               );
               CREATE TEMP TABLE ephemeral_workflows (id TEXT PRIMARY KEY NOT NULL);"#,
        )
        .unwrap();
        exec(
            &conn,
            r#"INSERT INTO workflows VALUES ('wf-1', '{"steps":[]}', 'package', 'user', '/root', 'pkg')"#,
        )
        .unwrap();
        exec(
            &conn,
            "INSERT INTO workflow_assets VALUES ('wf-1', 'a.txt')",
        )
        .unwrap();
        exec(&conn, "DELETE FROM workflows WHERE id = 'wf-1'").unwrap();
        assert_eq!(
            query_i64(&conn, "SELECT count(*) FROM workflow_assets").unwrap(),
            0
        );
    }
}

/// Matrix Row 13: Generated columns require `experimental_generated_columns`; `STORED` fails, `VIRTUAL` passes.
#[test]
fn generated_columns_require_flag_and_stored_unsupported() {
    let dir = tempfile::tempdir().unwrap();

    let db1 = dir.path().join("row13_default.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&db1, DatabaseOpts::new()).unwrap();
        assert!(matches!(
            exec(
                &conn,
                "CREATE TABLE g1 (a INT, b INT GENERATED ALWAYS AS (a+1) VIRTUAL)"
            )
            .unwrap_err(),
            LimboError::ParseError(_)
        ));
    }

    let db2 = dir.path().join("row13_flag.sqlite");
    {
        let (_db, conn) =
            open_rw_nofollow(&db2, DatabaseOpts::new().with_generated_columns(true)).unwrap();
        assert!(matches!(
            exec(
                &conn,
                "CREATE TABLE g2 (a INT, b INT GENERATED ALWAYS AS (a+1) STORED)"
            )
            .unwrap_err(),
            LimboError::ParseError(_)
        ));
        exec(
            &conn,
            "CREATE TABLE g3 (a INT, b INT GENERATED ALWAYS AS (a+1) VIRTUAL)",
        )
        .unwrap();
        exec(&conn, "INSERT INTO g3 (a) VALUES (41)").unwrap();
        assert_eq!(query_i64(&conn, "SELECT b FROM g3").unwrap(), 42);
    }
}

/// Matrix Row 14: JSON/JSONB functions, P15 subquery boundary, and `x/read` digest `STATE_BYTES`
/// ASCII + multibyte UTF-8 boundary lengths + single-file `ReadOnly` publication.
#[test]
fn json_jsonb_functions_and_digest_byte_length_boundaries() {
    const STATE_BYTES: i64 = 1_048_576;
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row14.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();

    // Core JSON/JSONB functions and P15 subtype boundary.
    assert_eq!(
        query_string(&conn, r#"SELECT typeof(jsonb('{"a":1}'))"#).unwrap(),
        "blob"
    );
    assert_eq!(
        query_string(&conn, r#"SELECT json(jsonb('{"a":1}'))"#).unwrap(),
        r#"{"a":1}"#
    );
    assert_eq!(
        query_i64(&conn, r#"SELECT json_valid('{"a":1}')"#).unwrap(),
        1
    );
    assert_eq!(
        query_string(&conn, r#"SELECT json_type('{"a":1}')"#).unwrap(),
        "object"
    );
    assert_eq!(
        query_i64(&conn, r#"SELECT json_extract('{"a":7}', '$.a')"#).unwrap(),
        7
    );
    assert_eq!(
        query_string(&conn, r#"SELECT json_set('{"a":1}', '$.b', 2)"#).unwrap(),
        r#"{"a":1,"b":2}"#
    );
    assert_eq!(
        query_string(&conn, r#"SELECT json_patch('{"a":1}', '{"b":2}')"#).unwrap(),
        r#"{"a":1,"b":2}"#
    );
    assert_eq!(
        query_string(&conn, r#"SELECT json_remove('{"a":1,"b":2}', '$.b')"#).unwrap(),
        r#"{"a":1}"#
    );
    assert_eq!(
        query_i64(&conn, r#"SELECT count(*) FROM json_each('[10,20,30]')"#).unwrap(),
        3
    );
    assert_eq!(
        query_string(
            &conn,
            r#"SELECT typeof(v) FROM (SELECT json('{"k":1}') AS v)"#
        )
        .unwrap(),
        "text"
    );
    let p15_rows = query_rows(
        &conn,
        r#"SELECT json_array(d), json_array(json(d)) FROM (SELECT json('{"k":1}') AS d)"#,
    )
    .unwrap();
    assert_eq!(p15_rows.len(), 1);
    let (p15_unwrapped, p15_retagged) = match (p15_rows[0].first(), p15_rows[0].get(1)) {
        (Some(Value::Text(a)), Some(Value::Text(b))) => (a.as_str(), b.as_str()),
        other => panic!("expected two text JSON values for P15 probe, got {other:?}"),
    };
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(p15_unwrapped).unwrap(),
        serde_json::json!(["{\"k\":1}"])
    );
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(p15_retagged).unwrap(),
        serde_json::json!([{"k":1}])
    );

    // Digest kv_entries(value_json BLOB) exact byte-length boundary checks (ASCII + multibyte "あ").
    exec(
        &conn,
        "CREATE TABLE kv_entries (k TEXT PRIMARY KEY, value_json BLOB NOT NULL)",
    )
    .unwrap();
    let cases: [(&str, String, i64, bool); 7] = [
        (
            "ascii_small",
            format!(r#"{{"v":"{}"}}"#, "a".repeat(100_000)),
            100_012,
            true,
        ),
        (
            "ascii_exact_1m",
            format!(r#"{{"v":"{}"}}"#, "a".repeat(1_048_564)),
            1_048_576,
            true,
        ),
        (
            "ascii_over_1m_4",
            format!(r#"{{"v":"{}"}}"#, "a".repeat(1_048_568)),
            1_048_580,
            false,
        ),
        (
            "ascii_over_1m_5",
            format!(r#"{{"v":"{}"}}"#, "a".repeat(1_048_569)),
            1_048_581,
            false,
        ),
        (
            "utf8_just_under_1m",
            format!(r#"{{"v":"{}"}}"#, "あ".repeat(349_521)),
            1_048_575,
            true,
        ),
        (
            "utf8_just_over_1m",
            format!(r#"{{"v":"{}"}}"#, "あ".repeat(349_522)),
            1_048_578,
            false,
        ),
        (
            "utf8_chars_lt_1m_bytes_gt_1m",
            format!(r#"{{"v":"{}"}}"#, "あ".repeat(400_000)),
            1_200_012,
            false,
        ),
    ];
    for (k, json_text, expected_len, expected_selected) in &cases {
        query_rows_bound(
            &conn,
            "INSERT INTO kv_entries (k, value_json) VALUES (?1, jsonb(?2))",
            &[
                Value::from_text((*k).to_owned()),
                Value::from_text(json_text.clone()),
            ],
        )
        .unwrap();
        let meta = query_rows_bound(
            &conn,
            "SELECT typeof(value_json), length(value_json) FROM kv_entries WHERE k = ?1",
            &[Value::build_text(*k)],
        )
        .unwrap();
        assert_eq!(meta[0][0], Value::build_text("blob"), "case {k}");
        assert_eq!(meta[0][1], Value::from_i64(*expected_len), "case {k}");

        let guarded = query_rows_bound(
            &conn,
            "SELECT json(value_json) FROM kv_entries WHERE k = ?1 AND length(value_json) <= ?2",
            &[Value::build_text(*k), Value::from_i64(STATE_BYTES)],
        )
        .unwrap();
        assert_eq!(
            !guarded.is_empty(),
            *expected_selected,
            "guard parity for {k}"
        );
    }

    // Single-file wal_checkpoint(TRUNCATE) publication reads cleanly via ReadOnly with zero sidecars.
    let (busy, log, ckpt) = checkpoint_truncate(&conn).unwrap();
    assert_eq!(busy, 0);
    assert_eq!(log, ckpt);
    drop(conn);
    drop(_db);
    let published = dir.path().join("published.sqlite");
    fs::copy(&db_path, &published).unwrap();
    let (_rdb, rconn) = open_ro_nofollow(&published, OpenFlags::ReadOnly).unwrap();
    assert_eq!(
        query_i64(&rconn, "SELECT count(*) FROM kv_entries").unwrap(),
        7
    );
}

/// Matrix Row 15: Stored-NFC column replacement (`UNIQUE(scope_nfc, key_nfc)`) + admission verification
/// replaces unsafe C-ABI custom scalar functions (`cache_nfc`).
#[test]
fn stored_nfc_columns_and_admission_check() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row15.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();

    exec_batch(
        &conn,
        "CREATE TABLE cache_entries (
             scope TEXT NOT NULL,
             key TEXT NOT NULL,
             scope_nfc TEXT NOT NULL,
             key_nfc TEXT NOT NULL,
             payload BLOB NOT NULL,
             UNIQUE(scope_nfc, key_nfc)
         );",
    )
    .unwrap();
    // Composed U+00E9 ("café") vs decomposed "cafe\u{0301}" normalize to identical NFC "caf\u{00e9}".
    let nfc_key = "caf\u{00e9}";
    let nfd_key = "cafe\u{0301}";
    query_rows_bound(
        &conn,
        "INSERT INTO cache_entries VALUES (?1, ?2, ?3, ?4, ?5)",
        &[
            Value::build_text("default"),
            Value::build_text(nfd_key),
            Value::build_text("default"),
            Value::build_text(nfc_key),
            Value::from_blob(b"v1".to_vec()),
        ],
    )
    .unwrap();
    // Duplicate canonical key fails UNIQUE(scope_nfc, key_nfc).
    let dup = query_rows_bound(
        &conn,
        "INSERT INTO cache_entries VALUES (?1, ?2, ?3, ?4, ?5)",
        &[
            Value::build_text("default"),
            Value::build_text(nfc_key),
            Value::build_text("default"),
            Value::build_text(nfc_key),
            Value::from_blob(b"v2".to_vec()),
        ],
    );
    assert!(matches!(dup, Err(LimboError::Constraint(_))));

    // Tampered stored NFC column is caught by admission scan before serving reads.
    exec(
        &conn,
        "INSERT INTO cache_entries VALUES ('alpha', 'item', 'beta', 'item', X'01')",
    )
    .unwrap();
    let rows = query_rows(
        &conn,
        "SELECT scope, key, scope_nfc, key_nfc FROM cache_entries",
    )
    .unwrap();
    let mismatch = rows.iter().any(|r| {
        let scope = match &r[0] {
            Value::Text(t) => t.as_str(),
            _ => "",
        };
        let stored_scope_nfc = match &r[2] {
            Value::Text(t) => t.as_str(),
            _ => "",
        };
        scope != stored_scope_nfc
    });
    assert!(
        mismatch,
        "admission scan must detect mismatched stored NFC columns"
    );
}

/// Matrix Row 16: Executably verify that neither `turso::core::Connection` nor async
/// `turso::Connection` exposes inherent `update_hook`, `commit_hook`, or `set_authorizer`
/// methods in `turso = "=0.8.4"`. Because Rust resolves inherent methods ahead of extension-trait
/// methods, adding any of those APIs to Turso would immediately fail compilation/assertion here.
#[test]
fn hooks_and_authorizer_absent_on_turso_connection() {
    trait ProbeAbsentHookApis {
        fn update_hook(&self) -> &'static str {
            "absent"
        }
        fn commit_hook(&self) -> &'static str {
            "absent"
        }
        fn set_authorizer(&self) -> &'static str {
            "absent"
        }
    }
    impl ProbeAbsentHookApis for Connection {}
    impl ProbeAbsentHookApis for turso::Connection {}

    fn assert_async_conn_surface(conn: &turso::Connection) {
        assert_eq!(conn.update_hook(), "absent");
        assert_eq!(conn.commit_hook(), "absent");
        assert_eq!(conn.set_authorizer(), "absent");
    }
    let _check_async_fn: fn(&turso::Connection) = assert_async_conn_surface;

    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row16.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();
    // Call via direct inherent-first method resolution on &Connection:
    let raw: &Connection = &conn;
    assert_eq!(raw.update_hook(), "absent");
    assert_eq!(raw.commit_hook(), "absent");
    assert_eq!(raw.set_authorizer(), "absent");

    exec(&conn, "CREATE TABLE t (id INTEGER PRIMARY KEY)").unwrap();
    exec(&conn, "INSERT INTO t VALUES (1)").unwrap();
    assert_eq!(query_i64(&conn, "SELECT id FROM t").unwrap(), 1);
}

/// Matrix Row 18: `VACUUM`, `VACUUM INTO`, `auto_vacuum`, `locking_mode`, and peer exclusion.
#[test]
fn vacuum_auto_vacuum_and_locking_mode() {
    const CHILD_DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW18_DB";
    if let Ok(path) = std::env::var(CHILD_DB_ENV) {
        let err = open_rw_nofollow(Path::new(&path), DatabaseOpts::new().with_vacuum(true))
            .err()
            .expect("exclusive vacuum open while peer holds mp_wal must fail");
        assert!(
            matches!(err, LimboError::LockingError(_)),
            "expected LockingError, got {err:?}"
        );
        return;
    }

    let dir = tempfile::tempdir().unwrap();

    // 1. VACUUM shrinks file size with experimental_vacuum=true; VACUUM INTO writes compact copy.
    let db_path = dir.path().join("row18.sqlite");
    let into_path = dir.path().join("row18_into.sqlite");
    {
        let (_db, conn) =
            open_rw_nofollow(&db_path, DatabaseOpts::new().with_vacuum(true)).unwrap();
        exec(
            &conn,
            "CREATE TABLE blob_t (id INTEGER PRIMARY KEY, b BLOB)",
        )
        .unwrap();
        for i in 1..=20 {
            query_rows_bound(
                &conn,
                "INSERT INTO blob_t VALUES (?1, ?2)",
                &[Value::from_i64(i), Value::from_blob(vec![0xAB; 4096])],
            )
            .unwrap();
        }
        let _ = checkpoint_truncate(&conn).unwrap();
        let big_size = fs::metadata(&db_path).unwrap().len();

        exec(&conn, "DELETE FROM blob_t WHERE id > 1").unwrap();
        let _ = checkpoint_truncate(&conn).unwrap();
        assert!(query_i64(&conn, "PRAGMA page_count").unwrap() > 0);
        assert!(query_i64(&conn, "PRAGMA freelist_count").unwrap() > 0);
        assert_eq!(query_i64(&conn, "PRAGMA page_size").unwrap(), 4096);

        exec(&conn, &format!("VACUUM INTO '{}'", into_path.display())).unwrap();
        exec(&conn, "VACUUM").unwrap();
        let _ = checkpoint_truncate(&conn).unwrap();
        let small_size = fs::metadata(&db_path).unwrap().len();
        assert!(
            small_size < big_size,
            "VACUUM must shrink DB ({big_size} -> {small_size})"
        );
        assert!(fs::metadata(&into_path).unwrap().len() < big_size);
        assert_eq!(
            query_string(&conn, "PRAGMA locking_mode = EXCLUSIVE").unwrap(),
            "exclusive"
        );
    }

    // 2. VACUUM is incompatible with multiprocess_wal=true, while VACUUM INTO succeeds;
    //    exclusive open while peer holds mp_wal fails with LockingError.
    let mp_path = dir.path().join("row18_mp.sqlite");
    let mp_into = dir.path().join("row18_mp_into.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(
            &mp_path,
            DatabaseOpts::new()
                .with_multiprocess_wal(true)
                .with_vacuum(true),
        )
        .unwrap();
        exec(&conn, "CREATE TABLE t (v INT)").unwrap();
        exec(&conn, "INSERT INTO t VALUES (1)").unwrap();
        assert!(matches!(
            exec(&conn, "VACUUM").unwrap_err(),
            LimboError::ParseError(_)
        ));
        exec(&conn, &format!("VACUUM INTO '{}'", mp_into.display())).unwrap();

        let st = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "features_and_gaps::vacuum_auto_vacuum_and_locking_mode",
            ])
            .env(CHILD_DB_ENV, &mp_path)
            .status()
            .unwrap();
        assert!(st.success());
    }

    // 3. Without experimental_autovacuum, both INCREMENTAL and FULL fail (only NONE passes);
    //    even WITH experimental_autovacuum, INCREMENTAL fails on first write/page-1 init with
    //    InternalError("Incremental auto-vacuum is not supported"), and FULL leaves freed pages unshrunk.
    let av_default = dir.path().join("row18_av_default.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&av_default, DatabaseOpts::new()).unwrap();
        assert!(exec(&conn, "PRAGMA auto_vacuum = NONE").is_ok());
        assert!(matches!(
            exec(&conn, "PRAGMA auto_vacuum = INCREMENTAL").unwrap_err(),
            LimboError::InvalidArgument(_)
        ));
        assert!(matches!(
            exec(&conn, "PRAGMA auto_vacuum = FULL").unwrap_err(),
            LimboError::InvalidArgument(_)
        ));
    }
    let av_inc = dir.path().join("row18_av_inc.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(
            &av_inc,
            DatabaseOpts::new().with_autovacuum(true).with_vacuum(true),
        )
        .unwrap();
        exec(&conn, "PRAGMA auto_vacuum = INCREMENTAL").unwrap();
        let err = exec(&conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, b BLOB)").unwrap_err();
        assert!(
            matches!(err, LimboError::InternalError(ref m) if m.contains("Incremental auto-vacuum")),
            "expected incremental auto-vacuum InternalError, got {err:?}"
        );
    }
    let av_full = dir.path().join("row18_av_full.sqlite");
    {
        let (_db, conn) =
            open_rw_nofollow(&av_full, DatabaseOpts::new().with_autovacuum(true)).unwrap();
        exec(&conn, "PRAGMA auto_vacuum = FULL").unwrap();
        exec(&conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, b BLOB)").unwrap();
        for i in 1..=20 {
            query_rows_bound(
                &conn,
                "INSERT INTO t VALUES (?1, ?2)",
                &[Value::from_i64(i), Value::from_blob(vec![0xCD; 4096])],
            )
            .unwrap();
        }
        let _ = checkpoint_truncate(&conn).unwrap();
        let pages_before = query_i64(&conn, "PRAGMA page_count").unwrap();
        exec(&conn, "DELETE FROM t WHERE id > 1").unwrap();
        let _ = checkpoint_truncate(&conn).unwrap();
        let pages_after = query_i64(&conn, "PRAGMA page_count").unwrap();
        let freelist_after = query_i64(&conn, "PRAGMA freelist_count").unwrap();
        assert!(
            pages_after == pages_before && freelist_after > 0,
            "expected auto_vacuum=FULL to leave freed pages unshrunk (pages {pages_before}->{pages_after}, freelist={freelist_after})"
        );
    }
}

/// Matrix Row 19: Statement interruption, progress handler inside `current_thread` Tokio runtime,
/// and custom busy handler invocation.
#[tokio::test(flavor = "current_thread")]
async fn statement_interrupt_progress_and_busy_handler() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row19.sqlite");
    let (_db, conn) =
        open_rw_nofollow(&db_path, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();

    // 1. Interrupt long recursive CTE from another thread while current_thread Tokio runtime is blocked.
    let conn_for_cancel = Arc::clone(&conn);
    let cancel_thread = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(40));
        conn_for_cancel.interrupt();
    });
    let err = query_rows(
        &conn,
        "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<50000000) SELECT sum(x) FROM n",
    )
    .unwrap_err();
    cancel_thread.join().unwrap();
    assert!(
        matches!(err, LimboError::Interrupt),
        "expected Interrupt, got {err:?}"
    );

    // 2. Progress handler interrupts deterministically:
    //    - Statement::run_with_row_callback returns Err(LimboError::Interrupt)
    //    - Statement::step returns Ok(StepResult::Interrupt)
    //    - Statement::run_collect_rows AND Statement::run_ignore_rows mis-map Interrupt -> Err(LimboError::Busy)!
    let progress_hits = Arc::new(AtomicUsize::new(0));
    let hits_clone = Arc::clone(&progress_hits);
    conn.set_progress_handler(
        1_000,
        Some(Box::new(move || {
            hits_clone.fetch_add(1, Ordering::SeqCst);
            true
        })),
    );
    let cte = "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<500000) SELECT sum(x) FROM n";

    let err_cb = query_rows(&conn, cte).unwrap_err();
    assert!(
        matches!(err_cb, LimboError::Interrupt),
        "run_with_row_callback must return Interrupt, got {err_cb:?}"
    );
    assert!(progress_hits.load(Ordering::SeqCst) >= 1);

    // Direct Statement::step() returns StepResult::Interrupt:
    let mut step_stmt = conn.prepare(cte).unwrap();
    let step_res = loop {
        match step_stmt.step().unwrap() {
            turso::core::StepResult::IO | turso::core::StepResult::Yield => continue,
            other => break other,
        }
    };
    assert!(
        matches!(step_res, turso::core::StepResult::Interrupt),
        "Statement::step must return StepResult::Interrupt, got {step_res:?}"
    );
    drop(step_stmt);

    // Discouraged helper Statement::run_collect_rows() mis-maps Interrupt to LimboError::Busy:
    let mut collect_stmt = conn.prepare(cte).unwrap();
    let err_collect = collect_stmt.run_collect_rows().unwrap_err();
    assert!(
        matches!(err_collect, LimboError::Busy),
        "expected run_collect_rows to mis-map Interrupt to Busy in turso 0.8.4, got {err_collect:?}"
    );
    drop(collect_stmt);

    // Discouraged helper Statement::run_ignore_rows() also mis-maps Interrupt to LimboError::Busy:
    let mut ignore_stmt = conn.prepare(cte).unwrap();
    let err_ignore = ignore_stmt.run_ignore_rows().unwrap_err();
    assert!(
        matches!(err_ignore, LimboError::Busy),
        "expected run_ignore_rows to mis-map Interrupt to Busy in turso 0.8.4, got {err_ignore:?}"
    );
    drop(ignore_stmt);

    conn.set_progress_handler(0, None);

    // 3. Note Turso 0.8.4 behavior: conn.interrupt() on an idle connection (no active root statement)
    //    is a no-op (unlike SQLite), so noko-sqlitex checks CancellationToken explicitly via progress handler.
    conn.interrupt();
    assert!(!conn.is_interrupted());

    // 4. Custom busy handler invoked on contention and returns Busy when callback returns false.
    let (_db2, conn2) =
        open_rw_nofollow(&db_path, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
    exec(&conn, "CREATE TABLE lock_t (id INTEGER PRIMARY KEY)").unwrap();
    exec(&conn, "BEGIN IMMEDIATE").unwrap();
    let busy_calls = Arc::new(AtomicUsize::new(0));
    let busy_clone = Arc::clone(&busy_calls);
    conn2.set_busy_handler(Some(Box::new(move |_count| {
        if busy_clone.fetch_add(1, Ordering::SeqCst) < 2 {
            1
        } else {
            0
        }
    })));
    let err = exec(&conn2, "BEGIN IMMEDIATE").unwrap_err();
    assert!(
        matches!(err, LimboError::Busy),
        "expected Busy, got {err:?}"
    );
    assert!(busy_calls.load(Ordering::SeqCst) >= 1);
    exec(&conn, "ROLLBACK").unwrap();
}

/// Matrix Row 20: Synchronous `turso::core` API is `Send + Sync` without Tokio runtime, and
/// safe-Rust custom `IO` (`BoundIo` pattern with `MemoryIO` for `etilqs_*`) vacuums cleanly.
#[test]
fn sync_core_api_send_sync_and_custom_bound_io() {
    fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<Database>();
    assert_send_sync::<Connection>();

    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row20.sqlite");
    let plan = Arc::new(FaultPlan {
        memory_temp_files: true,
        ..Default::default()
    });
    let io = Arc::new(FaultIo::new(&db_path, plan));
    let db = open_db(
        &db_path,
        OpenFlags::Create,
        DatabaseOpts::new().with_vacuum(true),
        io,
    )
    .unwrap();
    let conn = db.connect().unwrap();
    exec(&conn, "CREATE TABLE t (k TEXT PRIMARY KEY, v BLOB)").unwrap();
    exec(&conn, "INSERT INTO t VALUES ('a', X'deadbeef')").unwrap();
    exec(&conn, "VACUUM").unwrap();
    let _ = checkpoint_truncate(&conn).unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM t").unwrap(), 1);
}

/// Matrix Row 21: Misc SQL idioms (`SAVEPOINT`, `RETURNING`, empty `BLOB`, table-valued pragmas,
/// tuple-subquery `DELETE`, seed materialization).
#[test]
fn misc_sql_idioms_and_seed_materialization() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row21.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();

    exec_batch(
        &conn,
        "PRAGMA application_id = 1380533064;
         PRAGMA user_version = 2;
         PRAGMA foreign_keys = ON;
         PRAGMA defer_foreign_keys = OFF;
         PRAGMA cache_size = -2000;
         PRAGMA wal_autocheckpoint = 1000;
         CREATE TABLE kv (scope TEXT NOT NULL, key TEXT NOT NULL, val BLOB NOT NULL, PRIMARY KEY (scope, key));",
    )
    .unwrap();

    // SAVEPOINT / ROLLBACK TO / RELEASE
    exec(&conn, "BEGIN IMMEDIATE").unwrap();
    exec(&conn, "INSERT INTO kv VALUES ('s', 'k1', X'01')").unwrap();
    exec(&conn, "SAVEPOINT sp1").unwrap();
    exec(&conn, "INSERT INTO kv VALUES ('s', 'k2', X'02')").unwrap();
    exec(&conn, "ROLLBACK TO sp1").unwrap();
    exec(&conn, "RELEASE sp1").unwrap();
    exec(&conn, "COMMIT").unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM kv").unwrap(), 1);

    // ON CONFLICT ... DO UPDATE ... RETURNING + empty BLOB
    let rows = query_rows_bound(
        &conn,
        "INSERT INTO kv (scope, key, val) VALUES ('s', 'k1', ?1)
         ON CONFLICT(scope, key) DO UPDATE SET val = excluded.val
         RETURNING typeof(val), length(val)",
        &[Value::from_blob(Vec::new())],
    )
    .unwrap();
    assert_eq!(rows[0][0], Value::build_text("blob"));
    assert_eq!(rows[0][1], Value::from_i64(0));

    // Table-valued pragmas (pragma_user_version, parameterized pragma_table_info)
    assert_eq!(
        query_i64(&conn, "SELECT user_version FROM pragma_user_version").unwrap(),
        2
    );
    let cols = query_rows_bound(
        &conn,
        "SELECT name FROM pragma_table_info(?1) ORDER BY cid",
        &[Value::build_text("kv")],
    )
    .unwrap();
    assert_eq!(cols.len(), 3);

    // Tuple-subquery DELETE
    exec(
        &conn,
        "DELETE FROM kv WHERE (scope, key) = (SELECT scope, key FROM kv LIMIT 1)",
    )
    .unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM kv").unwrap(), 0);

    // Temp-file seed materialization
    let (busy, log, ckpt) = checkpoint_truncate(&conn).unwrap();
    assert_eq!(busy, 0);
    assert_eq!(log, ckpt);
    let seed_bytes = fs::read(&db_path).unwrap();
    assert!(seed_bytes.len() >= 4096);
    assert_eq!(&seed_bytes[..16], b"SQLite format 3\0");
    assert_eq!(
        query_i64(&conn, "PRAGMA application_id").unwrap(),
        1380533064
    );
    assert!(query_i64(&conn, "PRAGMA schema_version").unwrap() >= 1);
    assert!(
        query_i64(
            &conn,
            "SELECT count(*) FROM sqlite_master WHERE type='table'"
        )
        .unwrap()
            >= 1
    );
}
