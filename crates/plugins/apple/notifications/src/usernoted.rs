//! Read a private snapshot of the notification database.
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_native::NativeCapabilities;
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use serde_json::Value;
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// Snapshot the usernoted database and decode each record payload.
pub fn read(native: &dyn NativeCapabilities, cache_root: &Path) -> Result<Vec<Value>, AppleError> {
    let root = native.darwin_user_dir()?;
    let source = root.join("com.apple.notificationcenter/db2/db");
    let snapshot =
        noko_plugin_apple_filestore::snapshot_sqlite_db(&source, cache_root, "usernoted")?;
    let db = Database::open(
        &snapshot,
        OpenMode::StrictReadOnly,
        &SqliteOptions::default(),
        CancellationToken::new(),
    )
    .map_err(|_| AppleError::NativeFailure)?;
    let mut stmt = db
        .connection()
        .prepare("SELECT data FROM record")
        .map_err(|_| AppleError::NativeFailure)?;
    let rows = stmt
        .query_map([], |row| row.get::<_, Vec<u8>>(0))
        .map_err(|_| AppleError::NativeFailure)?;
    rows.map(|row| crate::bplist::decode(&row.map_err(|_| AppleError::NativeFailure)?))
        .collect()
}
