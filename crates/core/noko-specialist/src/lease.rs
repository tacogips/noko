use chrono::{DateTime, Utc};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;

use crate::router::format_utc_seconds;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceLease {
    pub holder: String,
    pub generation: i64,
    pub stale_after: String,
}

pub fn init_lease_schema_tx(tx: &mut Tx<'_>) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute_batch(
        "CREATE TABLE IF NOT EXISTS specialist_service_leases (
            name TEXT PRIMARY KEY, holder TEXT, generation INTEGER NOT NULL,
            stale_after TEXT NOT NULL
        );",
    )
}

pub fn acquire_lease_tx(
    tx: &mut Tx<'_>,
    name: &str,
    holder: &str,
    now: DateTime<Utc>,
    stale_after: DateTime<Utc>,
) -> Result<Option<ServiceLease>, noko_sqlitex::turso::SqlitexError> {
    let conn = tx.connection();
    let now = format_utc_seconds(now);
    let stale_after = format_utc_seconds(stale_after);
    conn.execute(
        "INSERT OR IGNORE INTO specialist_service_leases(name,holder,generation,stale_after)
         VALUES (?1,NULL,0,'')",
        params![name],
    )?;
    let changed = conn.execute(
        "UPDATE specialist_service_leases SET holder=?2,generation=generation+1,stale_after=?4
         WHERE name=?1 AND (holder IS NULL OR stale_after < ?3)",
        params![name, holder, now, stale_after],
    )?;
    if changed == 0 {
        return Ok(None);
    }
    conn.query_row(
        "SELECT holder,generation,stale_after FROM specialist_service_leases WHERE name=?1",
        params![name],
        |row| {
            Ok(ServiceLease {
                holder: row.get(0)?,
                generation: row.get(1)?,
                stale_after: row.get(2)?,
            })
        },
    )
    .optional()
}

pub fn renew_lease_tx(
    tx: &mut Tx<'_>,
    name: &str,
    holder: &str,
    generation: i64,
    stale_after: DateTime<Utc>,
) -> Result<bool, noko_sqlitex::turso::SqlitexError> {
    Ok(tx.connection().execute(
        "UPDATE specialist_service_leases SET stale_after=?4 WHERE name=?1 AND holder=?2 AND generation=?3",
        params![name, holder, generation, format_utc_seconds(stale_after)],
    )? == 1)
}

pub fn release_lease_tx(
    tx: &mut Tx<'_>,
    name: &str,
    holder: &str,
    generation: i64,
) -> Result<bool, noko_sqlitex::turso::SqlitexError> {
    Ok(tx.connection().execute(
        "UPDATE specialist_service_leases SET holder=NULL WHERE name=?1 AND holder=?2 AND generation=?3",
        params![name, holder, generation],
    )? == 1)
}
