//! Private SQLite database initialization and migrations.
use noko_sqlitex::{Database, Migration, Migrator, SqliteOptions, SqlitexError, Txn};
use std::{path::Path, time::Duration};

/// Database initialization errors.
#[derive(Debug, thiserror::Error)]
pub enum OpenError {
    /// Private storage could not be prepared.
    #[error(transparent)]
    Storage(#[from] noko_fsafe::FsafeError),
    /// Database access or migration failed.
    #[error(transparent)]
    Database(#[from] SqlitexError),
    /// The database path has no valid file name.
    #[error("invalid database path")]
    InvalidPath,
}

/// Open a private database and apply its ordered migrations.
pub fn open(path: &Path, _clock: &dyn noko_clock::Clock) -> Result<Database, OpenError> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or(OpenError::InvalidPath)?;
    noko_fsafe::ensure_private_dir(parent, &Default::default())?;
    let root = noko_fsafe::Root::open(parent, false, None)?;
    let (_created, _) = root.open_lock_file(name, 0o600)?;
    let _file = root.open_private_writable_descriptor(name)?;
    let opts = SqliteOptions {
        busy_timeout: Duration::from_secs(5),
        ..SqliteOptions::writable_default()
    };
    let (db, _) = Migrator::open_and_migrate(
        path,
        &opts,
        MIGRATIONS.len() as u32,
        MIGRATIONS,
        Default::default(),
    )?;
    Ok(db)
}

fn migrate_handshake(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::handshake::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_outbox(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::outbox::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_telemetry(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::telemetry::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_scheduler(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::scheduler::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_bundle(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::bundle::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_delegate_main(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::delegate_main::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_delegate_sub(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::delegate_sub::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_sub_refusals(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::delegate_sub::REFUSAL_MIGRATION_SQL)?;
    Ok(())
}

const MIGRATIONS: &[Migration] = &[
    Migration {
        from_version: 0,
        to_version: 1,
        apply: migrate_handshake,
    },
    Migration {
        from_version: 1,
        to_version: 2,
        apply: migrate_outbox,
    },
    Migration {
        from_version: 2,
        to_version: 3,
        apply: migrate_telemetry,
    },
    Migration {
        from_version: 3,
        to_version: 4,
        apply: migrate_scheduler,
    },
    Migration {
        from_version: 4,
        to_version: 5,
        apply: migrate_bundle,
    },
    Migration {
        from_version: 5,
        to_version: 6,
        apply: migrate_delegate_main,
    },
    Migration {
        from_version: 6,
        to_version: 7,
        apply: migrate_delegate_sub,
    },
    Migration {
        from_version: 7,
        to_version: 8,
        apply: migrate_sub_refusals,
    },
];

#[cfg(test)]
mod tests {
    use ring::digest::{SHA256, digest};

    #[test]
    fn released_migration_sql_is_pinned() {
        let migrations = [
            (
                crate::handshake::MIGRATION_SQL,
                "6d803d0235c248a505dd15f19d48f0bde30bbf1a8f63bb9611b3f35fbde0abc7",
            ),
            (
                crate::outbox::MIGRATION_SQL,
                "fd16da0515aed8ea53af0fdd1ebe1a79f872ce29dc5725c9bd6ff5d6ea336f12",
            ),
            (
                crate::telemetry::MIGRATION_SQL,
                "67e22c0a419f4e16fa4959404656472d650a79deb63b758c3276664ee1e66a62",
            ),
            (
                crate::scheduler::MIGRATION_SQL,
                "d873e6ff526d45e75dd166e0d19a9c15bcd89c4f61bac7c26af1fb18bcb7080c",
            ),
            (
                crate::bundle::MIGRATION_SQL,
                "b4c9108b6b050e064ee9cfd39a5d4a9c128985c9aa3282fe5bfa88d7bf6a723e",
            ),
            (
                crate::delegate_main::MIGRATION_SQL,
                "2939b84cb67b0d7cf356f2401d34ba420707e4f43ff84cce3c776546b3847f1e",
            ),
            (
                crate::delegate_sub::MIGRATION_SQL,
                "dba95d7c44094fcd10236efa6fe0d4b36b45334bcbc8f80d8c37b93a6cc0c35e",
            ),
            (
                crate::delegate_sub::REFUSAL_MIGRATION_SQL,
                "88e1f0c169ef3442a5038ef8bba867cca3c59c714dd6bf7b3a8262b801c9f9d9",
            ),
        ];
        assert_eq!(super::MIGRATIONS.len(), migrations.len());
        for (index, ((sql, expected), migration)) in
            migrations.iter().zip(super::MIGRATIONS).enumerate()
        {
            assert_eq!(migration.from_version, index as u32);
            assert_eq!(migration.to_version, index as u32 + 1);
            let actual: String = digest(&SHA256, sql.as_bytes())
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect();
            assert_eq!(actual, *expected);
        }
    }
}
