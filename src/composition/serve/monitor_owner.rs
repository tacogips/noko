//! Exclusive lifetime ownership of monitors sharing a runtime database.
use std::path::Path;

pub(super) fn try_acquire(
    store: &noko_store_sqlite::SqliteStore,
) -> Result<Option<noko_flock::LockFile>, String> {
    let path = store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT file FROM pragma_database_list WHERE name='main'",
                    [],
                    |row| row.get::<_, String>(0),
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
        })
        .map_err(|error| error.to_string())?;
    let parent = Path::new(&path)
        .parent()
        .filter(|_| !path.is_empty())
        .ok_or("monitor store has no filesystem directory")?;
    let root = noko_fsafe::Root::open(parent, true, None).map_err(|error| error.to_string())?;
    let (file, info) = root
        .open_lock_file("monitor-owner.lock", 0o600)
        .map_err(|error| error.to_string())?;
    noko_fsafe::check_owner_policy(
        &info,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
        noko_fsafe::current_euid(),
    )
    .map_err(|error| error.to_string())?;
    let lock = noko_flock::LockFile::from_file(file);
    if !lock
        .try_lock(noko_flock::LockMode::Exclusive)
        .map_err(|error| error.to_string())?
    {
        return Ok(None);
    }
    store
        .recover_monitor_authorities()
        .map_err(|error| error.to_string())?;
    Ok(Some(lock))
}
