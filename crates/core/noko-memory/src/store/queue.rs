//! Bounded durable FIFO with explicit acknowledgement and scoped receipts.
use super::{MemoryError, MemoryId, MemoryStore};
use noko_sqlitex::turso::{OptionalExtension, TransactionBehavior, params};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};

fn invalid() -> MemoryError {
    MemoryError::Query("invalid or exhausted durable queue".into())
}

impl MemoryStore<'_> {
    /// Execute one atomic queue transition in the admitted memory database.
    #[allow(clippy::too_many_arguments)]
    pub fn durable_queue(
        &self,
        id: &MemoryId,
        workflow: &str,
        node: Option<&str>,
        tag: &str,
        action: &str,
        request: &str,
        value: Option<&Value>,
    ) -> Result<Value, MemoryError> {
        let valid = |s: &str, max| {
            !s.trim().is_empty() && s.len() <= max && !s.chars().any(char::is_control)
        };
        if !valid(workflow, 512)
            || node.is_some_and(|n| !valid(n, 512))
            || !valid(tag, 512)
            || !valid(request, 128)
        {
            return Err(invalid());
        }
        if !matches!(action, "enqueue" | "consume" | "ack")
            || (action == "enqueue") != value.is_some()
        {
            return Err(invalid());
        }
        let encoded = value.map(super::records::canonical_payload).transpose()?;
        if encoded.as_ref().is_some_and(|v| v.len() > 256 * 1024) {
            return Err(invalid());
        }
        let scope = serde_json::to_string(&(workflow, node, tag))?;
        let Some(mut conn) = self.open(id, action == "enqueue")? else {
            return Ok(if action == "consume" {
                json!({"status":"empty"})
            } else {
                json!({"status":"missing"})
            });
        };
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS durable_queue_items (seq INTEGER PRIMARY KEY, scope TEXT NOT NULL, request TEXT NOT NULL, digest BLOB NOT NULL, data TEXT, claim TEXT, UNIQUE(scope,request)); CREATE TABLE IF NOT EXISTS durable_queue_claims (scope TEXT NOT NULL, request TEXT NOT NULL, item INTEGER NOT NULL, acked INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(scope,request)); CREATE INDEX IF NOT EXISTS durable_queue_scope ON durable_queue_items(scope,seq);")?;
        let result = match action {
            "enqueue" => {
                let data = encoded.as_deref().ok_or_else(invalid)?;
                let hash = digest(&SHA256, data.as_bytes());
                let prior: Option<Vec<u8>> = tx
                    .query_row(
                        "SELECT digest FROM durable_queue_items WHERE scope=?1 AND request=?2",
                        params![scope, request],
                        |r| r.get(0),
                    )
                    .optional()?;
                if let Some(prior) = prior {
                    if prior != hash.as_ref() {
                        return Err(invalid());
                    }
                    json!({"status":"duplicate"})
                } else {
                    let (total, pending): (i64, i64) = tx.query_row(
                        "SELECT count(*),count(data) FROM durable_queue_items WHERE scope=?1",
                        params![scope],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )?;
                    if total >= 1024 || pending >= 256 {
                        return Err(invalid());
                    }
                    tx.execute("INSERT INTO durable_queue_items(scope,request,digest,data) VALUES(?1,?2,?3,?4)", params![scope,request,hash.as_ref(),data])?;
                    json!({"status":"enqueued"})
                }
            }
            "consume" => {
                let prior: Option<(i64,i64,Option<String>)> = tx.query_row("SELECT c.item,c.acked,i.data FROM durable_queue_claims c JOIN durable_queue_items i ON i.seq=c.item WHERE c.scope=?1 AND c.request=?2", params![scope,request], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
                if let Some((_item, acked, data)) = prior {
                    if acked != 0 {
                        json!({"status":"acknowledged"})
                    } else {
                        json!({"status":"claimed","value":serde_json::from_str::<Value>(&data.ok_or_else(invalid)?)?})
                    }
                } else {
                    let row: Option<(i64,Option<String>,Option<String>)> = tx.query_row("SELECT seq,claim,data FROM durable_queue_items WHERE scope=?1 AND data IS NOT NULL ORDER BY seq LIMIT 1", params![scope], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
                    match row {
                        None => json!({"status":"empty"}),
                        Some((_, Some(_), _)) => json!({"status":"busy"}),
                        Some((seq, None, Some(data))) => {
                            let count: i64 = tx.query_row(
                                "SELECT count(*) FROM durable_queue_claims WHERE scope=?1",
                                params![scope],
                                |r| r.get(0),
                            )?;
                            if count >= 1024 {
                                return Err(invalid());
                            }
                            tx.execute(
                                "UPDATE durable_queue_items SET claim=?1 WHERE seq=?2",
                                params![request, seq],
                            )?;
                            tx.execute("INSERT INTO durable_queue_claims(scope,request,item) VALUES(?1,?2,?3)", params![scope,request,seq])?;
                            json!({"status":"claimed","value":serde_json::from_str::<Value>(&data)?})
                        }
                        _ => return Err(invalid()),
                    }
                }
            }
            _ => {
                let prior: Option<(i64, i64)> = tx
                    .query_row(
                        "SELECT item,acked FROM durable_queue_claims WHERE scope=?1 AND request=?2",
                        params![scope, request],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?;
                match prior {
                    None => json!({"status":"missing"}),
                    Some((_, 1)) => json!({"status":"acknowledged"}),
                    Some((seq, _)) => {
                        tx.execute(
                            "UPDATE durable_queue_items SET data=NULL WHERE seq=?1 AND scope=?2",
                            params![seq, scope],
                        )?;
                        tx.execute(
                            "UPDATE durable_queue_claims SET acked=1 WHERE scope=?1 AND request=?2",
                            params![scope, request],
                        )?;
                        json!({"status":"acknowledged"})
                    }
                }
            }
        };
        tx.commit()?;
        Ok(result)
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn queue_replay_preserves_feature_off_payload() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let clock = noko_clock::SystemClock;
        let store = MemoryStore::new(&root, &clock);
        let id = MemoryId::new("memory").unwrap();
        let value: Value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap();
        assert_eq!(
            store
                .durable_queue(&id, "flow", None, "tag", "enqueue", "request", Some(&value))
                .unwrap()["status"],
            "enqueued"
        );
        let conn = store.open(&id, false).unwrap().unwrap();
        let persisted: String = conn
            .query_row("SELECT data FROM durable_queue_items", (), |row| row.get(0))
            .unwrap();
        assert_eq!(persisted, r#"{"a":3,"z":{"a":2,"z":1}}"#);
        drop(conn);
        assert_eq!(
            store
                .durable_queue(&id, "flow", None, "tag", "enqueue", "request", Some(&value))
                .unwrap()["status"],
            "duplicate"
        );
        let claimed = store
            .durable_queue(&id, "flow", None, "tag", "consume", "claim", None)
            .unwrap();
        assert_eq!(claimed["value"], value);
    }
}
