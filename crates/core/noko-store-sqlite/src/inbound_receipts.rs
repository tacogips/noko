//! Durable admission and bounded retention of authenticated inbound events.
use crate::{SqliteStore, Tx};
use noko_session::StoreError;
use noko_sqlitex::turso::params;

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_inbound_receipts (
 origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL,
 PRIMARY KEY (origin, workflow, receipt)
);
CREATE TABLE IF NOT EXISTS workflow_inbound_receipt_state (
 origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL,
 session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER,
 PRIMARY KEY (origin, workflow, receipt)
);
CREATE TABLE IF NOT EXISTS workflow_inbound_receipt_counts (origin TEXT PRIMARY KEY, count INTEGER NOT NULL);
INSERT OR IGNORE INTO workflow_inbound_receipt_counts SELECT origin, count(*) FROM workflow_inbound_receipts GROUP BY origin;
CREATE TRIGGER IF NOT EXISTS inbound_receipt_count_insert AFTER INSERT ON workflow_inbound_receipts BEGIN
 INSERT INTO workflow_inbound_receipt_counts VALUES (NEW.origin, 1) ON CONFLICT(origin) DO UPDATE SET count=count+1;
END;
CREATE TRIGGER IF NOT EXISTS inbound_receipt_count_delete AFTER DELETE ON workflow_inbound_receipts BEGIN
 UPDATE workflow_inbound_receipt_counts SET count=count-1 WHERE origin=OLD.origin;
END;
CREATE INDEX IF NOT EXISTS inbound_receipt_retention
 ON workflow_inbound_receipt_state(origin, delivered_at);
INSERT OR IGNORE INTO workflow_inbound_receipt_state
 (origin, workflow, receipt, created_at)
 SELECT origin, workflow, receipt, unixepoch() FROM workflow_inbound_receipts;
";

const MAX_RECEIPTS_PER_ORIGIN: usize = 65_536;
const RETENTION_SECONDS: i64 = 30 * 24 * 60 * 60;

pub(crate) fn migrate(conn: &noko_sqlitex::turso::Connection) -> Result<(), StoreError> {
    let mut stmt = conn
        .prepare("PRAGMA table_info(workflow_inbound_receipt_state)")
        .map_err(|e| StoreError::Backend(e.to_string()))?;
    let columns = stmt
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(|e| StoreError::Backend(e.to_string()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| StoreError::Backend(e.to_string()))?;
    if !columns.iter().any(|column| column == "outcome") {
        conn.execute_batch("ALTER TABLE workflow_inbound_receipt_state ADD COLUMN outcome TEXT NOT NULL DEFAULT 'uncertain'; ALTER TABLE workflow_inbound_receipt_state ADD COLUMN terminal_at INTEGER;").map_err(|e| StoreError::Backend(e.to_string()))?;
    }
    conn.execute_batch("CREATE INDEX IF NOT EXISTS inbound_receipt_terminal_retention ON workflow_inbound_receipt_state(origin, terminal_at); CREATE INDEX IF NOT EXISTS inbound_receipt_by_session ON workflow_inbound_receipt_state(session_id);").map_err(|e| StoreError::Backend(e.to_string()))?;
    Ok(())
}

/// Atomically admit an authenticated receipt alongside its session creation.
/// Prune confirmed deliveries and terminal no-effect or rejected receipts after the replay window.
pub fn claim_inbound_receipt_in(
    tx: &Tx<'_>,
    origin: &str,
    workflow: &str,
    receipt: &str,
    session_id: &str,
) -> Result<(), StoreError> {
    if [origin, workflow, receipt, session_id]
        .iter()
        .any(|part| part.is_empty() || part.len() > 1024)
    {
        return Err(StoreError::InvalidId);
    }
    let conn = tx.connection();
    // Separate indexed ranges avoid scanning every state row for the origin.
    for predicate in ["delivered_at", "terminal_at"] {
        let eligible = if predicate == "terminal_at" {
            " AND outcome IN ('no_effect','rejected')"
        } else {
            ""
        };
        let filter = format!("origin=?1 AND {predicate} <= unixepoch()-?2{eligible}");
        conn.execute(&format!("DELETE FROM workflow_inbound_receipts WHERE origin=?1 AND (origin, workflow, receipt) IN (SELECT origin, workflow, receipt FROM workflow_inbound_receipt_state WHERE {filter})"), params![origin, RETENTION_SECONDS]).map_err(|e| StoreError::Backend(e.to_string()))?;
        conn.execute(
            &format!("DELETE FROM workflow_inbound_receipt_state WHERE {filter}"),
            params![origin, RETENTION_SECONDS],
        )
        .map_err(|e| StoreError::Backend(e.to_string()))?;
    }
    let duplicate: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM workflow_inbound_receipts WHERE origin=?1 AND workflow=?2 AND receipt=?3)", params![origin, workflow, receipt], |row| row.get::<_, i64>(0).map(|v| v != 0)).map_err(|e| StoreError::Backend(e.to_string()))?;
    if duplicate {
        return Err(StoreError::InvocationConflict);
    }
    let count: i64 = conn
        .query_row(
            "SELECT COALESCE((SELECT count FROM workflow_inbound_receipt_counts WHERE origin=?1), 0)",
            params![origin],
            |row| row.get(0),
        )
        .map_err(|e| StoreError::Backend(e.to_string()))?;
    if count >= MAX_RECEIPTS_PER_ORIGIN as i64 {
        return Err(StoreError::InvalidLimit {
            field: "inbound_receipts_per_origin",
            value: MAX_RECEIPTS_PER_ORIGIN,
            min: 0,
            max: MAX_RECEIPTS_PER_ORIGIN,
        });
    }
    conn.execute(
        "INSERT INTO workflow_inbound_receipts (origin, workflow, receipt) VALUES (?1, ?2, ?3)",
        params![origin, workflow, receipt],
    )
    .map_err(|e| StoreError::Backend(e.to_string()))?;
    conn.execute("INSERT INTO workflow_inbound_receipt_state (origin, workflow, receipt, session_id, created_at, outcome) VALUES (?1, ?2, ?3, ?4, unixepoch(), 'pending')", params![origin, workflow, receipt, session_id]).map_err(|e| StoreError::Backend(e.to_string()))?;
    Ok(())
}

/// A receipt's non-payload operational metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InboundReceiptSummary {
    pub receipt: String,
    pub session_id: Option<String>,
    pub state: String,
    pub created_at: i64,
    pub delivered_at: Option<i64>,
    pub terminal_at: Option<i64>,
}

impl SqliteStore {
    /// List the most recently claimed receipts, with a bounded result count.
    pub fn list_inbound_receipts(
        &self,
        limit: u32,
    ) -> Result<Vec<InboundReceiptSummary>, StoreError> {
        if !(1..=1000).contains(&limit) {
            return Err(StoreError::InvalidLimit {
                field: "limit",
                value: limit as usize,
                min: 1,
                max: 1000,
            });
        }
        self.transaction(|tx| {
            let mut stmt = tx.connection().prepare("SELECT receipt, session_id, CASE outcome WHEN 'pending' THEN 'claimed' WHEN 'delivered' THEN 'delivered' WHEN 'rejected' THEN 'rejected' WHEN 'no_effect' THEN 'rejected' ELSE 'dispatch_started' END, created_at, delivered_at, terminal_at FROM workflow_inbound_receipt_state ORDER BY created_at DESC, rowid DESC LIMIT ?1").map_err(|e| StoreError::Backend(e.to_string()))?;
            let rows = stmt.query_map(params![limit], |row| Ok(InboundReceiptSummary { receipt: row.get(0)?, session_id: row.get(1)?, state: row.get(2)?, created_at: row.get(3)?, delivered_at: row.get(4)?, terminal_at: row.get(5)? })).map_err(|e| StoreError::Backend(e.to_string()))?;
            rows.collect::<Result<Vec<_>, _>>().map_err(|e| StoreError::Backend(e.to_string()))
        })
    }
    /// Fail an owned inbound session that never dispatched, while holding its exclusive host lock.
    pub fn fail_undispatched_inbound(
        &self,
        id: &noko_session::SessionId,
        owner: &str,
        workflow: &str,
    ) -> Result<noko_session::SessionSnapshot, StoreError> {
        self.immediate_transaction(|tx| {
            let (name, mut snapshot) = crate::session::load_owned(tx, id, owner)?.ok_or(StoreError::InvocationConflict)?;
            let pending: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_inbound_receipt_state WHERE session_id=?1 AND outcome='pending' AND terminal_at IS NULL) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1) AND NOT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase='active')", params![id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0)).map_err(|e| StoreError::Backend(e.to_string()))?;
            if name != workflow || !matches!(snapshot.status, noko_session::SessionStatus::Created | noko_session::SessionStatus::Running) || !snapshot.executions.is_empty() || !pending {
                return Err(StoreError::InvocationConflict);
            }
            crate::attempt_proof::fence_claims_in(tx, id)?;
            snapshot.status = noko_session::SessionStatus::Failed;
            snapshot.failure_kind = Some(noko_session::FailureKind::AdapterFailure);
            snapshot.updated_at = chrono::Utc::now();
            crate::session::save_claimed_authorized(tx, &snapshot, false, None)?;
            Ok(snapshot)
        })
    }

    /// Fence an outbound attempt before dispatch, preserving uncertain outcomes on crash.
    pub fn mark_inbound_receipt_dispatch_started(
        &self,
        origin: &str,
        workflow: &str,
        receipt: &str,
        session_id: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let changed = tx.connection().execute("UPDATE workflow_inbound_receipt_state SET outcome='uncertain', delivered_at=NULL WHERE origin=?1 AND workflow=?2 AND receipt=?3 AND session_id=?4 AND terminal_at IS NULL AND outcome IN ('pending','delivered','rejected')", params![origin, workflow, receipt, session_id]).map_err(|e| StoreError::Backend(e.to_string()))?;
            if changed != 1 { return Err(StoreError::InvocationConflict); }
            Ok(())
        })
    }

    /// Record an explicit outbound rejection after an attempt was fenced.
    pub fn mark_inbound_receipt_rejected(
        &self,
        origin: &str,
        workflow: &str,
        receipt: &str,
        session_id: &str,
    ) -> Result<(), StoreError> {
        self.set_inbound_receipt_outcome(
            origin,
            workflow,
            receipt,
            session_id,
            "rejected",
            "uncertain",
        )
    }

    fn set_inbound_receipt_outcome(
        &self,
        origin: &str,
        workflow: &str,
        receipt: &str,
        session_id: &str,
        next: &str,
        previous: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let changed = tx.connection().execute("UPDATE workflow_inbound_receipt_state SET outcome=?5 WHERE origin=?1 AND workflow=?2 AND receipt=?3 AND session_id=?4 AND terminal_at IS NULL AND outcome=?6", params![origin, workflow, receipt, session_id, next, previous]).map_err(|e| StoreError::Backend(e.to_string()))?;
            if changed != 1 { return Err(StoreError::InvocationConflict); }
            Ok(())
        })
    }

    /// Mark only an explicitly confirmed delivery eligible for eventual pruning.
    pub fn mark_inbound_receipt_delivered(
        &self,
        origin: &str,
        workflow: &str,
        receipt: &str,
        session_id: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let changed = tx.connection().execute("UPDATE workflow_inbound_receipt_state SET delivered_at=COALESCE(delivered_at, unixepoch()), outcome='delivered' WHERE origin=?1 AND workflow=?2 AND receipt=?3 AND session_id=?4 AND outcome='uncertain' AND terminal_at IS NULL", params![origin, workflow, receipt, session_id]).map_err(|e| StoreError::Backend(e.to_string()))?;
            if changed != 1 { return Err(StoreError::InvocationConflict); }
            Ok(())
        })
    }

    #[cfg(test)]
    fn claim_inbound_receipt(
        &self,
        origin: &str,
        workflow: &str,
        receipt: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            claim_inbound_receipt_in(tx, origin, workflow, receipt, "legacy")
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::schema;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::{Arc, Barrier};

    #[test]
    fn claims_survive_reopen_and_are_scoped() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        store
            .claim_inbound_receipt("origin-a", "workflow-a", "event")
            .unwrap();
        drop(store);
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        assert!(
            store
                .claim_inbound_receipt("origin-a", "workflow-a", "event")
                .is_err()
        );
        store
            .claim_inbound_receipt("origin-b", "workflow-a", "event")
            .unwrap();
        store
            .claim_inbound_receipt("origin-a", "workflow-b", "event")
            .unwrap();
    }

    #[test]
    fn retention_prunes_only_confirmed_delivery_and_preserves_scope() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        store
            .claim_inbound_receipt("origin", "workflow", "delivered")
            .unwrap();
        store
            .claim_inbound_receipt("origin", "workflow", "uncertain")
            .unwrap();
        store
            .mark_inbound_receipt_dispatch_started("origin", "workflow", "delivered", "legacy")
            .unwrap();
        store
            .mark_inbound_receipt_delivered("origin", "workflow", "delivered", "legacy")
            .unwrap();
        store.immediate_transaction(|tx| {
            tx.connection().execute("UPDATE workflow_inbound_receipt_state SET delivered_at=unixepoch()-?1-1 WHERE receipt='delivered'", params![RETENTION_SECONDS]).unwrap();
            Ok(())
        }).unwrap();
        store
            .claim_inbound_receipt("origin", "workflow", "new")
            .unwrap();
        store
            .claim_inbound_receipt("origin", "workflow", "delivered")
            .unwrap();
        assert!(matches!(
            store.claim_inbound_receipt("origin", "workflow", "uncertain"),
            Err(StoreError::InvocationConflict)
        ));
    }

    #[test]
    fn quota_is_per_origin_and_duplicates_remain_distinct() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        store.immediate_transaction(|tx| {
            tx.connection().execute_batch("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<65536) INSERT INTO workflow_inbound_receipts SELECT 'full','workflow',CAST(x AS TEXT) FROM n").unwrap();
            Ok(())
        }).unwrap();
        assert!(matches!(
            store.claim_inbound_receipt("full", "workflow", "1"),
            Err(StoreError::InvocationConflict)
        ));
        assert!(matches!(
            store.claim_inbound_receipt("full", "workflow", "new"),
            Err(StoreError::InvalidLimit { .. })
        ));
        store
            .claim_inbound_receipt("other", "workflow", "new")
            .unwrap();
    }

    #[test]
    fn legacy_receipts_are_migrated_conservatively() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.path().canonicalize().unwrap();
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        store
            .claim_inbound_receipt("origin", "workflow", "legacy")
            .unwrap();
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute_batch("DROP TABLE workflow_inbound_receipt_state")
                    .unwrap();
                Ok(())
            })
            .unwrap();
        drop(store);
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        store.immediate_transaction(|tx| {
            let (session, delivered): (Option<String>, Option<i64>) = tx.connection().query_row("SELECT session_id, delivered_at FROM workflow_inbound_receipt_state WHERE receipt='legacy'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
            assert_eq!((session, delivered), (None, None));
            Ok(())
        }).unwrap();
        assert!(matches!(
            store.claim_inbound_receipt("origin", "workflow", "legacy"),
            Err(StoreError::InvocationConflict)
        ));
    }

    #[test]
    fn migration_preserves_existing_state_and_initializes_counter() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.path().canonicalize().unwrap();
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        store
            .claim_inbound_receipt("origin", "workflow", "legacy")
            .unwrap();
        store.immediate_transaction(|tx| {
            tx.connection().execute_batch("DROP TABLE workflow_inbound_receipt_state; DROP TRIGGER inbound_receipt_count_insert; DROP TRIGGER inbound_receipt_count_delete; DROP TABLE workflow_inbound_receipt_counts; CREATE TABLE workflow_inbound_receipt_state (origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER, PRIMARY KEY (origin, workflow, receipt)); INSERT INTO workflow_inbound_receipt_state VALUES ('origin','workflow','legacy','legacy',1,NULL);").unwrap();
            Ok(())
        }).unwrap();
        drop(store);
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        store.immediate_transaction(|tx| {
            let state: (String, Option<i64>, i64) = tx.connection().query_row("SELECT s.outcome,s.terminal_at,c.count FROM workflow_inbound_receipt_state s JOIN workflow_inbound_receipt_counts c ON c.origin=s.origin WHERE s.receipt='legacy'", [], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?))).unwrap();
            assert_eq!(state, ("uncertain".into(), None, 1));
            Ok(())
        }).unwrap();
    }

    #[test]
    fn terminal_settlements_prune_without_pruning_uncertain_or_nonterminal() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        for receipt in ["no-effect", "rejected", "uncertain", "pending"] {
            store
                .claim_inbound_receipt("origin", "workflow", receipt)
                .unwrap();
        }
        for receipt in ["rejected", "uncertain"] {
            store
                .mark_inbound_receipt_dispatch_started("origin", "workflow", receipt, "legacy")
                .unwrap();
        }
        store
            .mark_inbound_receipt_rejected("origin", "workflow", "rejected", "legacy")
            .unwrap();
        store.immediate_transaction(|tx| {
            tx.connection().execute("UPDATE workflow_inbound_receipt_state SET terminal_at=unixepoch()-?1-1, outcome=CASE WHEN outcome='pending' THEN 'no_effect' ELSE outcome END WHERE receipt <> 'pending'", params![RETENTION_SECONDS]).unwrap();
            Ok(())
        }).unwrap();
        store
            .claim_inbound_receipt("origin", "workflow", "new")
            .unwrap();
        for receipt in ["no-effect", "rejected"] {
            store
                .claim_inbound_receipt("origin", "workflow", receipt)
                .unwrap();
        }
        for receipt in ["uncertain", "pending"] {
            assert!(matches!(
                store.claim_inbound_receipt("origin", "workflow", receipt),
                Err(StoreError::InvocationConflict)
            ));
        }
        store.immediate_transaction(|tx| {
            let (actual, tracked): (i64, i64) = tx.connection().query_row("SELECT (SELECT count(*) FROM workflow_inbound_receipts WHERE origin='origin'), (SELECT count FROM workflow_inbound_receipt_counts WHERE origin='origin')", [], |row| Ok((row.get(0)?, row.get(1)?))).unwrap();
            assert_eq!(actual, tracked);
            Ok(())
        }).unwrap();
    }

    #[test]
    fn delivery_rejects_no_effect_and_terminal_receipts() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        for receipt in ["no-effect", "terminal"] {
            store
                .claim_inbound_receipt("origin", "workflow", receipt)
                .unwrap();
        }
        store.immediate_transaction(|tx| {
            tx.connection().execute_batch("UPDATE workflow_inbound_receipt_state SET outcome='no_effect' WHERE receipt='no-effect'; UPDATE workflow_inbound_receipt_state SET outcome='uncertain', terminal_at=unixepoch() WHERE receipt='terminal';").unwrap();
            Ok(())
        }).unwrap();
        for receipt in ["no-effect", "terminal"] {
            assert!(matches!(
                store.mark_inbound_receipt_delivered("origin", "workflow", receipt, "legacy"),
                Err(StoreError::InvocationConflict)
            ));
        }
    }

    #[test]
    fn retry_fence_clears_previous_delivery_timestamp() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        store
            .claim_inbound_receipt("origin", "workflow", "event")
            .unwrap();
        store
            .mark_inbound_receipt_dispatch_started("origin", "workflow", "event", "legacy")
            .unwrap();
        store
            .mark_inbound_receipt_delivered("origin", "workflow", "event", "legacy")
            .unwrap();
        store
            .mark_inbound_receipt_dispatch_started("origin", "workflow", "event", "legacy")
            .unwrap();
        store.immediate_transaction(|tx| {
            let state: (String, Option<i64>) = tx.connection().query_row("SELECT outcome, delivered_at FROM workflow_inbound_receipt_state WHERE receipt='event'", [], |row| Ok((row.get(0)?, row.get(1)?))).unwrap();
            assert_eq!(state, ("uncertain".into(), None));
            Ok(())
        }).unwrap();
    }

    #[test]
    fn independent_connections_admit_only_one_claim() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let first =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        let second =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        let barrier = Arc::new(Barrier::new(2));
        let handles: Vec<_> = [first, second]
            .into_iter()
            .map(|store| {
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    store.claim_inbound_receipt("origin", "workflow", "event")
                })
            })
            .collect();
        let results: Vec<_> = handles
            .into_iter()
            .map(|handle| handle.join().unwrap())
            .collect();
        assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
        assert_eq!(
            results
                .iter()
                .filter(|result| matches!(result, Err(StoreError::InvocationConflict)))
                .count(),
            1
        );
    }
}
