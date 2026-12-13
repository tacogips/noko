//! Generation stamping and schema creation inside one immediate transaction.
#![forbid(unsafe_code)]
use super::riela;
use crate::error::backend;
use crate::policy::CURRENT_GENERATION;
use noko_session::store::StoreError;
use noko_sqlitex::turso::{Database, TransactionBehavior, params};

/// Verify the admitted generation and migrate it to [`CURRENT_GENERATION`].
///
/// Schema creation and the `user_version` bump commit together, so an
/// interrupted initialization never leaves a half-initialized generation.
pub(super) fn run(db: &mut Database, generation: u32, is_riela: bool) -> Result<(), StoreError> {
    let connection = db.connection_mut();
    if is_riela {
        let (busy, _, _): (i64, i64, i64) = connection
            .query_row("PRAGMA wal_checkpoint(FULL)", (), |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .map_err(backend)?;
        if busy != 0 {
            return Err(StoreError::Backend("Riela WAL checkpoint is busy".into()));
        }
    }
    let tx = connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(backend)?;
    let conn = tx.connection();
    let actual: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(backend)?;
    if actual != generation {
        return Err(StoreError::ConcurrentProbeMutation);
    }
    let imported = if is_riela {
        let snapshots = riela::snapshots(conn)?;
        riela::archive(conn)?;
        snapshots
    } else {
        Vec::new()
    };
    for schema in [
        crate::session::SCHEMA,
        crate::definition_apply::SCHEMA,
        crate::git_lineage::SCHEMA,
        crate::auxiliary::SCHEMA,
        crate::journal::SCHEMA,
        crate::manager_control::SCHEMA,
        crate::inbound_receipts::SCHEMA,
    ] {
        conn.execute_batch(schema).map_err(backend)?;
    }
    crate::inbound_receipts::migrate(conn)?;
    crate::loop_baseline::migrate(conn)?;
    for schema in [
        crate::definition_history::SCHEMA,
        crate::routine::SCHEMA,
        crate::backend_events::SCHEMA,
        crate::workflows::SCHEMA,
    ] {
        conn.execute_batch(schema).map_err(backend)?;
    }
    let authority = catalog_authority()?;
    conn.execute(
        "INSERT OR IGNORE INTO catalog_authority(id,authority_id,created_at) VALUES(1,?1,strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
        params![authority],
    )
    .map_err(backend)?;
    for snapshot in &imported {
        crate::session::save(&crate::tx::Tx::new(&tx), snapshot)?;
    }
    if actual != CURRENT_GENERATION {
        conn.pragma_update(None, "user_version", CURRENT_GENERATION)
            .map_err(backend)?;
    }
    tx.commit().map_err(backend)?;
    Ok(())
}

fn catalog_authority() -> Result<String, StoreError> {
    let mut uuid = [0_u8; 16];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut uuid)
        .map_err(|_| backend("cannot generate catalog authority"))?;
    uuid[6] = (uuid[6] & 0x0f) | 0x40;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    let hex = uuid
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}
