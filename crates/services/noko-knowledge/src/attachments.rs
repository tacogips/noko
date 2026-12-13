use crate::{KnowledgeError, Result, SqliteKnowledgeStore, notes::change};
use noko_sqlitex::turso::{Connection, params};
use ring::digest::{SHA256, digest};
use std::fmt::Write as _;
pub(crate) fn attach(
    store: &SqliteKnowledgeStore,
    bytes: &[u8],
    media_type: &str,
) -> Result<String> {
    crate::schema::write(
        &mut *store.lock()?,
        noko_sqlitex::turso::TransactionBehavior::Deferred,
        |c| attach_in_transaction(store, c, bytes, media_type),
    )
}

pub(crate) fn attach_in_transaction(
    store: &SqliteKnowledgeStore,
    tx: &Connection,
    bytes: &[u8],
    media_type: &str,
) -> Result<String> {
    if bytes.len() > 32 * 1024 * 1024 {
        return Err(KnowledgeError::Invalid("attachment too large"));
    }
    store.root.require_identity()?;
    let mut hash = String::with_capacity(64);
    for byte in digest(&SHA256, bytes).as_ref() {
        write!(&mut hash, "{byte:02x}").map_err(|_| KnowledgeError::Invalid("digest"))?;
    }
    let exists: i64 = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM attachments WHERE sha256=?1)",
        params![hash],
        |r| r.get(0),
    )?;
    if exists != 0 {
        if store.root.read_file(&hash, 32 * 1024 * 1024)? != bytes {
            return Err(KnowledgeError::Invalid("attachment content mismatch"));
        }
    } else {
        store.root.write_atomic(&hash, bytes, 0o600)?;
        tx.execute(
            "INSERT INTO attachments(sha256,size,media_type) VALUES(?1,?2,?3)",
            params![
                hash,
                i64::try_from(bytes.len())
                    .map_err(|_| KnowledgeError::Invalid("attachment too large"))?,
                media_type
            ],
        )?;
        change(
            tx,
            "attachment",
            &hash,
            "create",
            &store.clock.now().to_rfc3339(),
        )?;
    }
    Ok(hash)
}
