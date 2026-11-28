use crate::{Database, OpenMode, SqliteOptions, SqlitexError, Txn};
use rusqlite::TransactionBehavior;
use std::path::Path;
use tokio_util::sync::CancellationToken;

pub struct Migration {
    pub from_version: u32,
    pub to_version: u32,
    pub apply: fn(&mut Txn<'_>) -> Result<(), SqlitexError>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MigrationReport {
    pub initial_version: u32,
    pub final_version: u32,
    pub applied_steps: usize,
}
pub struct Migrator;
impl Migrator {
    pub fn open_and_migrate(
        path: &Path,
        opts: &SqliteOptions,
        target: u32,
        migrations: &[Migration],
        cancel: CancellationToken,
    ) -> Result<(Database, MigrationReport), SqlitexError> {
        let mut opts = opts.clone();
        opts.max_supported_version = Some(target);
        let mut db = Database::open(path, OpenMode::ReadWriteCreate, &opts, cancel)?;
        let report = Self::migrate(&mut db, target, migrations)?;
        Ok((db, report))
    }
    pub fn migrate(
        db: &mut Database,
        target: u32,
        migrations: &[Migration],
    ) -> Result<MigrationReport, SqlitexError> {
        let mut initial = None;
        let mut applied = 0;
        loop {
            let (found, next) = db.with_transaction(TransactionBehavior::Immediate, |tx| {
                let found: u32 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
                if found > target {
                    return Err(SqlitexError::FutureSchemaVersion {
                        found,
                        max_supported: target,
                    });
                }
                if found == target {
                    return Ok((found, None));
                }
                let step = migrations
                    .iter()
                    .find(|m| {
                        m.from_version == found && m.to_version > found && m.to_version <= target
                    })
                    .ok_or_else(|| SqlitexError::UnmigratableSchemaVersion {
                        found,
                        min_supported: migrations
                            .iter()
                            .map(|m| m.from_version)
                            .min()
                            .unwrap_or(target),
                    })?;
                (step.apply)(tx)?;
                tx.connection()
                    .pragma_update(None, "user_version", step.to_version)?;
                Ok::<_, SqlitexError>((found, Some(step.to_version)))
            })?;
            let first = *initial.get_or_insert(found);
            match next {
                Some(_) => applied += 1,
                None => {
                    return Ok(MigrationReport {
                        initial_version: first,
                        final_version: found,
                        applied_steps: applied,
                    });
                }
            }
        }
    }
}
