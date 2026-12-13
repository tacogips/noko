use crate::{Change, Result};
use noko_sqlitex::turso::{Connection, SqlitexError, params};
pub(crate) fn since(c: &Connection, seq: u64, limit: usize) -> Result<Vec<Change>> {
    let mut q = c.prepare(
        "SELECT seq,entity_kind,entity_id,op,at FROM change_log WHERE seq>?1 ORDER BY seq LIMIT ?2",
    )?;
    let rows = q.query_map(
        params![
            i64::try_from(seq).unwrap_or(i64::MAX),
            i64::try_from(limit).unwrap_or(i64::MAX)
        ],
        |r| {
            Ok(Change {
                seq: u64::try_from(r.get::<_, i64>(0)?)
                    .map_err(|_| SqlitexError::IntegralValueOutOfRange(-1))?,
                entity_kind: r.get(1)?,
                entity_id: r.get(2)?,
                op: r.get(3)?,
                at: r.get(4)?,
            })
        },
    )?;
    Ok(rows.collect::<std::result::Result<Vec<_>, _>>()?)
}
