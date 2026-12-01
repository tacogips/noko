//! Atomic revision-checked replacement within the admitted cache transaction.
use super::*;
use rusqlite::OptionalExtension;

impl CacheStore {
    /// Replace one live entry only when its revision matches; `None` requires absence.
    /// The returned revision is bounded before the transaction commits.
    pub fn exchange(
        &self,
        id: &str,
        scope: &str,
        entry: &CachePut,
        expected: Option<&str>,
        now_ms: i64,
        max_output_bytes: i64,
    ) -> Result<serde_json::Value, CacheError> {
        validate(scope, [entry.key.as_str()], false)?;
        if expected.is_some_and(|r| !valid_revision(r))
            || !(1..=MAXIMUM_FRAME_BYTES).contains(&max_output_bytes)
        {
            return Err(CacheError::Invalid("exchange bounds"));
        }
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let fetched = chrono::DateTime::parse_from_rfc3339(&entry.fetched_at)
                .map_err(|_| CacheError::Invalid("fetchedAt"))?.timestamp_millis();
            if fetched < 0 || fetched > now_ms || fetched.saturating_add(policy.ttl_seconds * 1000) <= now_ms {
                return Err(CacheError::Invalid("fetchedAt"));
            }
            let current = read_entry(tx, scope, &entry.key, policy, false)?;
            let live = current.as_ref().filter(|e| {
                chrono::DateTime::parse_from_rfc3339(&e.expires_at)
                    .is_ok_and(|t| t.timestamp_millis() > now_ms)
            });
            if live.map(|e| e.revision.as_str()) != expected {
                return Err(CacheError::RevisionConflict(entry.key.clone()));
            }
            let payload = swift_json(&entry.payload)?;
            let bytes = i64::try_from(payload.len() + entry.key.len() + scope.len() + 512).map_err(|_| CacheError::Oversized)?;
            if bytes > policy.max_bytes.min(MAXIMUM_FRAME_BYTES) { return Err(CacheError::Oversized); }
            // The reserved namespace and durable sequence make every committed exchange
            // distinct, including after ordinary writes, expiry, deletion, or reopening.
            let seq = next_sequence(tx)?;
            let revision = format!("{EXCHANGE_REVISION_PREFIX}{seq:016x}0000000000000000");
            let output = serde_json::json!({"revision": revision});
            if i64::try_from(serde_json::to_vec(&output)?.len()).map_err(|_| CacheError::Oversized)? > max_output_bytes { return Err(CacheError::Oversized); }
            expire(tx, policy, now_ms)?;
            let existing: Option<(String, String)> = tx.query_row("SELECT scope,key FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)", params![scope,entry.key], |r| Ok((r.get(0)?,r.get(1)?))).optional()?;
            let (stored_scope, stored_key) = existing.unwrap_or_else(|| (scope.to_owned(), entry.key.clone()));
            let protected: i64 = tx.query_row("SELECT coalesce(sum(byte_count),0) FROM cache_entries WHERE protected=1", [], |r| r.get(0))?;
            let old_protected = live.filter(|e| e.protect_from_eviction).map_or(0, |e| e.byte_count);
            if protected - old_protected + bytes > policy.max_bytes { return Err(CacheError::ProtectedCapacity); }
            tx.execute("INSERT INTO cache_entries(scope,key,payload_json,fetched_ms,revision,byte_count,access_seq,protected) VALUES(?1,?2,?3,?4,?5,?6,?7,?8) ON CONFLICT(scope,key) DO UPDATE SET payload_json=excluded.payload_json,fetched_ms=excluded.fetched_ms,revision=excluded.revision,byte_count=excluded.byte_count,access_seq=excluded.access_seq,protected=max(cache_entries.protected,excluded.protected)", params![stored_scope,stored_key,payload,fetched,revision,bytes,seq,entry.protect_from_eviction])?;
            evict(tx, policy)?;
            Ok(output)
        })
    }
}
