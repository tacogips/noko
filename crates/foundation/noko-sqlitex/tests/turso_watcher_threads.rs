use noko_sqlitex::turso::{Database, SqliteOptions, SqlitexError};
use tokio_util::sync::CancellationToken;

#[test]
fn idle_cancellation_is_scoped_to_each_watcher() {
    let opts = SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let first_token = CancellationToken::new();
    let second_token = CancellationToken::new();
    let first = Database::open_in_memory(&opts, first_token.clone()).unwrap();
    let second = Database::open_in_memory(&opts, second_token.clone()).unwrap();
    first_token.cancel();
    assert!(matches!(
        first
            .connection()
            .query_row("SELECT 1", (), |row| row.get::<_, i64>(0)),
        Err(SqlitexError::Cancelled)
    ));
    assert_eq!(
        second
            .connection()
            .query_row("SELECT 2", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        2
    );
    drop(second);
    second_token.cancel();
}

#[test]
fn repeated_watcher_disposal_does_not_cancel_new_connections() {
    let opts = SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let mut old = Vec::new();
    for _ in 0..64 {
        let token = CancellationToken::new();
        let db = Database::open_in_memory(&opts, token.clone()).unwrap();
        assert_eq!(
            db.connection()
                .query_row("SELECT 3", (), |row| row.get::<_, i64>(0))
                .unwrap(),
            3
        );
        drop(db);
        old.push(token);
    }
    let token = CancellationToken::new();
    let db = Database::open_in_memory(&opts, token).unwrap();
    for old_token in old {
        old_token.cancel();
    }
    assert_eq!(
        db.connection()
            .query_row("SELECT 4", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        4
    );
}
