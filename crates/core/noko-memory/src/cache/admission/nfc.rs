//! Fail-closed verification of stored canonical cache keys (`D41-CACHE-NFC`).
use super::super::{CacheError, nfc};
use noko_sqlitex::turso::Connection;
use std::collections::HashSet;

/// Verify every row's stored `(scope_nfc, key_nfc)` against a fresh Rust NFC
/// normalization and reject canonical duplicates. Callers run this before any
/// lookup or mutation, so a rejected cache is left byte-for-byte unchanged.
pub(in crate::cache) fn validate(conn: &Connection) -> Result<(), CacheError> {
    let mut statement = conn.prepare("SELECT scope,key,scope_nfc,key_nfc FROM cache_entries")?;
    let mut rows = statement.query(())?;
    let mut seen = HashSet::new();
    let mut ambiguous = false;
    while let Some(row) = rows.next()? {
        let scope: String = row.get(0)?;
        let key: String = row.get(1)?;
        let stored_scope: String = row.get(2)?;
        let stored_key: String = row.get(3)?;
        let canonical = (nfc(&scope), nfc(&key));
        if canonical.0 != stored_scope || canonical.1 != stored_key {
            return Err(CacheError::Invalid("mismatched canonical cache keys"));
        }
        ambiguous |= !seen.insert(canonical);
    }
    if ambiguous {
        return Err(CacheError::Invalid("ambiguous canonical cache keys"));
    }
    Ok(())
}
