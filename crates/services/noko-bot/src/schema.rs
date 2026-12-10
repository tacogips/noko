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

fn migrate_store(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch(crate::store::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_activity(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::activity::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_requests(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::requests::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_epochs(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::epochs::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_memory(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::memory::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_jobs(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch(crate::jobs::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_suggestions(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::suggestions::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_activity_states(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch(
        "CREATE TABLE activity_states (bot_id TEXT NOT NULL, epoch INTEGER NOT NULL, state_json TEXT NOT NULL, PRIMARY KEY(bot_id,epoch));
         INSERT INTO activity_states SELECT e.bot_id,e.epoch,e.state_json FROM activity_events e WHERE e.seq=(SELECT MAX(last.seq) FROM activity_events last WHERE last.bot_id=e.bot_id AND last.epoch=e.epoch);
         CREATE TABLE activity_events_new (bot_id TEXT NOT NULL, seq INTEGER NOT NULL, epoch INTEGER NOT NULL, kind_json TEXT NOT NULL, text TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(bot_id,seq));
         INSERT INTO activity_events_new SELECT bot_id,seq,epoch,kind_json,text,at FROM activity_events;
         DROP TABLE activity_events;
         ALTER TABLE activity_events_new RENAME TO activity_events;
         CREATE INDEX activity_epoch ON activity_events(bot_id,epoch,seq);",
    )?;
    Ok(())
}

// Versions 5 through 7 originally contained placeholder migrations. Ensure
// databases that have already advanced past them receive these tables too.
fn migrate_extension_tables(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    migrate_memory(tx)?;
    migrate_jobs(tx)?;
    migrate_suggestions(tx)?;
    Ok(())
}

const MIGRATIONS: &[Migration] = &[
    Migration {
        from_version: 0,
        to_version: 1,
        apply: migrate_store,
    },
    Migration {
        from_version: 1,
        to_version: 2,
        apply: migrate_activity,
    },
    Migration {
        from_version: 2,
        to_version: 3,
        apply: migrate_requests,
    },
    Migration {
        from_version: 3,
        to_version: 4,
        apply: migrate_epochs,
    },
    Migration {
        from_version: 4,
        to_version: 5,
        apply: migrate_memory,
    },
    Migration {
        from_version: 5,
        to_version: 6,
        apply: migrate_jobs,
    },
    Migration {
        from_version: 6,
        to_version: 7,
        apply: migrate_suggestions,
    },
    Migration {
        from_version: 7,
        to_version: 8,
        apply: migrate_activity_states,
    },
    Migration {
        from_version: 8,
        to_version: 9,
        apply: migrate_extension_tables,
    },
];

#[cfg(test)]
mod migration_pin_tests {
    #[test]
    fn migration_history_has_pinned_hashes() {
        let source = include_str!("schema.rs");
        let pins: &[(&str, &str, u64)] = &[
            (
                "migrate_store",
                crate::store::MIGRATION_SQL,
                0x8404800093bea06c,
            ),
            (
                "migrate_activity",
                crate::activity::MIGRATION_SQL,
                0x652a55153e787e39,
            ),
            (
                "migrate_requests",
                crate::requests::MIGRATION_SQL,
                0x8c4bd8884f5bd41b,
            ),
            (
                "migrate_epochs",
                crate::epochs::MIGRATION_SQL,
                0x01540d782159d16d,
            ),
            (
                "migrate_memory",
                crate::memory::MIGRATION_SQL,
                0xf2e20e14fd3e5230,
            ),
            (
                "migrate_jobs",
                crate::jobs::MIGRATION_SQL,
                0xaac893b4518b1974,
            ),
            (
                "migrate_suggestions",
                crate::suggestions::MIGRATION_SQL,
                0xffbbb6e4e7831542,
            ),
            ("migrate_activity_states", "", 0xdec667d7f45ad4f8),
            ("migrate_extension_tables", "", 0x92114790c91467fc),
        ];
        assert_eq!(pins.len(), super::MIGRATIONS.len());
        let declarations = source
            .split_once("const MIGRATIONS:")
            .unwrap()
            .1
            .split_once("#[cfg(test)]")
            .unwrap()
            .0;
        let mut functions = declarations.lines().filter_map(|line| {
            line.trim()
                .strip_prefix("apply: ")
                .and_then(|name| name.strip_suffix(','))
        });
        for (index, (name, sql, expected)) in pins.iter().enumerate() {
            assert_eq!(
                functions.next(),
                Some(*name),
                "migration order changed at {index}"
            );
            assert_eq!(super::MIGRATIONS[index].from_version as usize, index);
            assert_eq!(super::MIGRATIONS[index].to_version as usize, index + 1);
            let body = source
                .split_once(&format!("fn {name}"))
                .expect("migration function missing")
                .1
                .split_once("\n}")
                .expect("migration function incomplete")
                .0;
            let hash = body
                .bytes()
                .chain("\n}".bytes())
                .chain(sql.bytes())
                .fold(0xcbf29ce484222325_u64, |hash, byte| {
                    (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3)
                });
            assert_eq!(hash, *expected, "migration {name} changed");
        }
    }
}
