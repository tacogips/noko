//! SQLite space estimation and guarded compaction for existing database files.
use rusqlite::{Connection, OpenFlags};
use std::path::Path;

/// Read page counts and page size without writing to the database.
pub fn page_stats(path: &Path) -> Result<(u64, u64, u64), String> {
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(|e| e.to_string())?;
    let read = |pragma: &str| -> Result<u64, String> {
        db.query_row(pragma, [], |row| row.get::<_, u32>(0))
            .map(u64::from)
            .map_err(|e| e.to_string())
    };
    Ok((
        read("PRAGMA page_count")?,
        read("PRAGMA freelist_count")?,
        read("PRAGMA page_size")?,
    ))
}

/// Vacuum an existing database, refusing concurrent writers unless explicitly allowed.
///
/// Exclusive locking mode retains SQLite's write lock between the admission
/// transaction and VACUUM, avoiding a check-then-vacuum race.
pub fn vacuum(path: &Path, allow_live_vacuum: bool) -> Result<(), String> {
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(|e| e.to_string())?;
    db.busy_timeout(std::time::Duration::ZERO)
        .map_err(|e| e.to_string())?;
    if !allow_live_vacuum {
        db.execute_batch("PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; COMMIT;")
            .map_err(|e| format!("vacuum refused: database is in use: {e}"))?;
    }
    db.execute_batch("VACUUM;").map_err(|e| e.to_string())
}
