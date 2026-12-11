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

fn migrate_state(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch(crate::state::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_output_ref(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::output_ref::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_approval(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::approval::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_inbox(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch(crate::inbox::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_knowledge_bot(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::research::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_distill(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch(crate::distill::MIGRATION_SQL)?;
    Ok(())
}

fn migrate_host_lease(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS bot_host_lease (host_id TEXT PRIMARY KEY, pid INTEGER NOT NULL, started_at INTEGER NOT NULL, heartbeat_at INTEGER NOT NULL)")?;
    Ok(())
}

fn migrate_failure_reason(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection()
        .execute_batch("ALTER TABLE drone_events ADD COLUMN failure_reason TEXT")?;
    Ok(())
}

fn migrate_pending_launches(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS pending_launches (proposal_id TEXT PRIMARY KEY, continuation_json TEXT NOT NULL)")?;
    Ok(())
}

fn migrate_recovery_plans(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE drone_launch_plans (drone TEXT PRIMARY KEY NOT NULL, plan_json TEXT NOT NULL, deadline_unix_ms INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS research_thread_failures(thread_ref TEXT PRIMARY KEY REFERENCES research_threads(thread_ref));")?;
    Ok(())
}

fn migrate_send_replay(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS send_proposals (dispatch_id TEXT PRIMARY KEY, proposal_id TEXT NOT NULL REFERENCES proposals(proposal_id)); CREATE TABLE IF NOT EXISTS research_handoffs (dispatch_id TEXT PRIMARY KEY, thread_ref TEXT NOT NULL REFERENCES research_threads(thread_ref));")?;
    Ok(())
}

fn migrate_dispatch_and_hooks(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS inbox_drone_dispatch (inbox_id INTEGER PRIMARY KEY REFERENCES inbox(id), drone_id TEXT NOT NULL UNIQUE); CREATE TABLE IF NOT EXISTS research_close_hooks(thread_ref TEXT PRIMARY KEY, note_id TEXT NOT NULL, outcome TEXT NOT NULL, error TEXT)")?;
    Ok(())
}

// Version 6 databases can predate the origin fields. Unknown historical origins
// are treated as generated and their grants are revoked during the upgrade.
fn migrate_approval_grants(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    let conn = tx.connection();
    let has_column = |table: &str, name: &str| -> Result<bool, rusqlite::Error> {
        let mut statement = conn.prepare(&format!("PRAGMA table_info({table})"))?;
        let names = statement.query_map([], |row| row.get::<_, String>(1))?;
        for column in names {
            if column? == name {
                return Ok(true);
            }
        }
        Ok(false)
    };
    if !has_column("proposals", "origin")? {
        conn.execute_batch(
            "ALTER TABLE proposals ADD COLUMN origin TEXT NOT NULL DEFAULT 'Generated';",
        )?;
    }
    if !has_column("approval_tokens", "origin")? {
        conn.execute_batch(
            "ALTER TABLE approval_tokens ADD COLUMN origin TEXT NOT NULL DEFAULT 'Generated';",
        )?;
    }
    conn.execute_batch("ALTER TABLE approval_tokens RENAME TO approval_tokens_old;
        CREATE TABLE approval_tokens (grant_id TEXT PRIMARY KEY NOT NULL, digest TEXT NOT NULL, issuer TEXT NOT NULL, origin TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0);
        INSERT INTO approval_tokens(grant_id,digest,issuer,origin,revoked) SELECT lower(hex(randomblob(16))),digest,issuer,origin,1 FROM approval_tokens_old;
        DROP TABLE approval_tokens_old;
        CREATE UNIQUE INDEX approval_one_policy ON approval_tokens(digest,issuer,origin) WHERE issuer='Policy';")?;
    Ok(())
}

fn migrate_dispatch_budget(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    // Some older databases passed the formerly empty inbox migration.
    tx.connection().execute_batch(crate::inbox::MIGRATION_SQL)?;
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS autonomous_dispatch_budget (inbox_id INTEGER PRIMARY KEY REFERENCES inbox(id), token_limit TEXT NOT NULL); CREATE TABLE autonomous_dispatch_budget_v14 (inbox_id INTEGER PRIMARY KEY REFERENCES inbox(id), token_limit INTEGER NOT NULL CHECK(typeof(token_limit) = 'integer' AND token_limit > 0)); INSERT INTO autonomous_dispatch_budget_v14 SELECT inbox_id, CASE WHEN CAST(CAST(token_limit AS INTEGER) AS TEXT) = token_limit THEN CAST(token_limit AS INTEGER) ELSE NULL END FROM autonomous_dispatch_budget; DROP TABLE autonomous_dispatch_budget; ALTER TABLE autonomous_dispatch_budget_v14 RENAME TO autonomous_dispatch_budget;")?;
    Ok(())
}

fn migrate_direct_task_dispatch(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE direct_task_dispatch (item TEXT NOT NULL, epoch TEXT NOT NULL, drone TEXT NOT NULL, topic TEXT NOT NULL, token_limit INTEGER NOT NULL CHECK(token_limit > 0), payload TEXT NOT NULL, PRIMARY KEY(item, epoch));")?;
    Ok(())
}

const MIGRATIONS: &[Migration] = &[
    Migration {
        from_version: 0,
        to_version: 1,
        apply: migrate_state,
    },
    Migration {
        from_version: 1,
        to_version: 2,
        apply: migrate_output_ref,
    },
    Migration {
        from_version: 2,
        to_version: 3,
        apply: migrate_approval,
    },
    Migration {
        from_version: 3,
        to_version: 4,
        apply: migrate_inbox,
    },
    Migration {
        from_version: 4,
        to_version: 5,
        apply: migrate_knowledge_bot,
    },
    Migration {
        from_version: 5,
        to_version: 6,
        apply: migrate_distill,
    },
    Migration {
        from_version: 6,
        to_version: 7,
        apply: migrate_approval_grants,
    },
    Migration {
        from_version: 7,
        to_version: 8,
        apply: migrate_host_lease,
    },
    Migration {
        from_version: 8,
        to_version: 9,
        apply: migrate_failure_reason,
    },
    Migration {
        from_version: 9,
        to_version: 10,
        apply: migrate_pending_launches,
    },
    Migration {
        from_version: 10,
        to_version: 11,
        apply: migrate_recovery_plans,
    },
    Migration {
        from_version: 11,
        to_version: 12,
        apply: migrate_send_replay,
    },
    Migration {
        from_version: 12,
        to_version: 13,
        apply: migrate_dispatch_and_hooks,
    },
    Migration {
        from_version: 13,
        to_version: 14,
        apply: migrate_dispatch_budget,
    },
    Migration {
        from_version: 14,
        to_version: 15,
        apply: migrate_direct_task_dispatch,
    },
];

#[cfg(test)]
mod migration_pin_tests {
    #[test]
    fn migration_history_has_pinned_hashes() {
        let source = include_str!("db.rs");
        let pins: &[(&str, &str, u64)] = &[
            (
                "migrate_state",
                crate::state::MIGRATION_SQL,
                0x5c8bb039d041c036,
            ),
            (
                "migrate_output_ref",
                crate::output_ref::MIGRATION_SQL,
                0x0cf54c81f5fb3e9c,
            ),
            (
                "migrate_approval",
                crate::approval::MIGRATION_SQL,
                0x6996a34443ec3799,
            ),
            (
                "migrate_inbox",
                crate::inbox::MIGRATION_SQL,
                0x808585b089fc8a69,
            ),
            (
                "migrate_knowledge_bot",
                crate::research::MIGRATION_SQL,
                0x53511f60aa7696a9,
            ),
            (
                "migrate_distill",
                crate::distill::MIGRATION_SQL,
                0x9c0c2b6fdd95d6a4,
            ),
            ("migrate_approval_grants", "", 0x834b417bb3aff678),
            ("migrate_host_lease", "", 0xa87a7b80e65a15ab),
            ("migrate_failure_reason", "", 0x1397c59d85c73d86),
            ("migrate_pending_launches", "", 0x364c5eff8c4d1194),
            ("migrate_recovery_plans", "", 0xcf79cc01d14fec8b),
            ("migrate_send_replay", "", 0x46c43dfab2998356),
            ("migrate_dispatch_and_hooks", "", 0x10e6d91e0db19b2f),
            ("migrate_dispatch_budget", "", 0xd52b9ed852563f67),
            ("migrate_direct_task_dispatch", "", 0xbd6dce5cbd73e144),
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
            // The research module was renamed without changing the persisted migration.
            // Preserve the original source spelling in the historical hash input.
            let body = if *name == "migrate_knowledge_bot" {
                body.replace("crate::research::", concat!("crate::knowledge", "_bot::"))
            } else {
                body.to_owned()
            };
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
