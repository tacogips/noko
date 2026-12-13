//! Session payload release differential fixture.
use crate::{
    pool::OraclePool,
    protocol::{OracleReply, OracleRequest},
};
use noko_sqlitex::turso::params;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{path::Path, time::Duration};

/// Seed a durable payload graph, release it through the public SQLite API, and
/// compare the remaining payload IDs to Lean's `releasePayloads` result.
/// IDs are decimal strings in the oracle protocol and persisted as SQL text.
pub fn compare_release(
    oracle: &Path,
    direct: &[u64],
    payloads: &[u64],
    edges: &[(u64, u64)],
) -> Result<(), String> {
    let (survivors, projection) = release_projected(direct, payloads, edges)?;
    let mut expected = oracle_release(oracle, &projection, Some(&survivors))?;
    expected.sort();
    if survivors != expected {
        return Err(format!(
            "payload survivors differ: store={survivors:?} oracle={expected:?}"
        ));
    }
    Ok(())
}

/// Run the durable SQL operation and return its sorted post-state.
pub fn release(
    direct: &[u64],
    payloads: &[u64],
    edges: &[(u64, u64)],
) -> Result<Vec<String>, String> {
    Ok(release_projected(direct, payloads, edges)?.0)
}

type ReleaseProjection = (Vec<String>, Vec<String>, Vec<(String, String)>);

fn release_projected(
    direct: &[u64],
    payloads: &[u64],
    edges: &[(u64, u64)],
) -> Result<(Vec<String>, ReleaseProjection), String> {
    let root = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let path = root.path().canonicalize().map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::schema::open(&path).map_err(|e| e.to_string())?;
    let store = noko_store_sqlite::session::SqliteStore::from_database(db);
    store
        .transaction(|tx| {
            let c = tx.connection();
            for id in payloads {
                c.execute(
                    "INSERT INTO workflow_runtime_payloads VALUES('root',?1,X'01')",
                    params![id.to_string()],
                )
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            }
            for (i, id) in direct.iter().enumerate() {
                c.execute(
                    "INSERT INTO workflow_runtime_executions VALUES('session',?1,'root',?2)",
                    params![i.to_string(), id.to_string()],
                )
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            }
            for (parent, child) in edges {
                c.execute(
                    "INSERT INTO workflow_runtime_payload_refs VALUES('root',?1,?2)",
                    params![parent.to_string(), child.to_string()],
                )
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            }
            let read_ids = |sql: &str| -> Result<Vec<String>, noko_session::store::StoreError> {
                let mut stmt = c.prepare(sql).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
                let rows = stmt.query_map([], |r| r.get(0)).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
                rows.collect::<Result<Vec<_>, _>>().map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))
            };
            let direct = read_ids("SELECT payload_sha256 FROM workflow_runtime_executions ORDER BY session_id, ordinal")?;
            let payloads = read_ids("SELECT sha256 FROM workflow_runtime_payloads ORDER BY sha256")?;
            let mut stmt = c.prepare("SELECT parent_sha256, child_sha256 FROM workflow_runtime_payload_refs ORDER BY parent_sha256, child_sha256").map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let edges = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?.collect::<Result<Vec<_>, _>>().map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let projection = (direct, payloads, edges);
            noko_store_sqlite::payload::release_unreferenced_payloads(tx)?;
            let mut stmt = c
                .prepare("SELECT sha256 FROM workflow_runtime_payloads ORDER BY sha256")
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let rows = stmt
                .query_map([], |r| r.get::<_, String>(0))
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let survivors = rows.collect::<Result<Vec<_>, _>>()
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            Ok((survivors, projection))
        })
        .map_err(|e| e.to_string())
}

fn oracle_release(
    oracle: &Path,
    projection: &ReleaseProjection,
    survivors: Option<&[String]>,
) -> Result<Vec<String>, String> {
    let (direct, payloads, edges) = projection;
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| e.to_string())?;
    let query = |function: &str, args| -> Result<serde_json::Value, String> {
        let request = OracleRequest {
            id: 0,
            module: "Core.SessionStore".into(),
            function: function.into(),
            args,
        };
        match pool.request(&request).map_err(|e| e.to_string())? {
            OracleReply::Ok { result, .. } => Ok(result),
            OracleReply::Err { error, .. } => Err(format!("oracle: {error}")),
        }
    };
    let args = json!({"directRefs":direct,"payloads":payloads,"edges":edges});
    let mut result: Vec<String> = serde_json::from_value(query("releasePayloads", args)?)
        .map_err(|e| format!("oracle: {e}"))?;
    result.sort();
    if let Some(survivors) = survivors {
        let mut fuel: Vec<String> = serde_json::from_value(query("releaseFuel", json!({"directRefs":direct,"payloads":payloads,"edges":edges,"fuel":payloads.len().to_string()}))?).map_err(|e| format!("oracle: {e}"))?;
        fuel.sort();
        if fuel != survivors {
            return Err(format!(
                "releaseFuel differs: store={survivors:?} oracle={fuel:?}"
            ));
        }
        let mut ps = payloads.clone();
        let mut es = edges.clone();
        for _ in 0..=payloads.len() {
            let value = query(
                "sweepStep",
                json!({"directRefs":direct,"payloads":ps,"fragEdges":es}),
            )?;
            let (next_ps, next_es): (Vec<String>, Vec<(String, String)>) =
                serde_json::from_value(value).map_err(|e| format!("oracle: {e}"))?;
            if next_ps == ps && next_es == es {
                break;
            }
            ps = next_ps;
            es = next_es;
        }
        ps.sort();
        if ps != survivors {
            return Err(format!(
                "sweepStep fixpoint differs: store={survivors:?} oracle={ps:?}"
            ));
        }
        for id in payloads {
            let referenced = query(
                "isReferenced",
                json!({"directRefs":direct,"fragEdges":es,"p":id}),
            )?
            .as_bool()
            .ok_or("malformed isReferenced result")?;
            if referenced != survivors.contains(id) {
                return Err(format!("isReferenced differs for payload {id}"));
            }
        }
    }
    Ok(result)
}

/// Named session model divergences. None are currently recorded.
pub const SESSION_DIVERGENCES: &[(&str, &str)] = &[];

/// A single session operation and its initial durable fixture.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Op {
    Release {
        direct: Vec<u64>,
        payloads: Vec<u64>,
        edges: Vec<(u64, u64)>,
    },
    Family {
        family: Vec<u64>,
        rows: Vec<(u64, bool, Option<u64>)>,
        pinned: Vec<u64>,
    },
}

fn result_snapshot(decision: Option<&str>, survivors: &[String]) -> super::LogicalSnapshot {
    let mut snapshot = super::LogicalSnapshot::default();
    let mut rows = Vec::new();
    for id in survivors {
        let mut row = super::LogicalRow::new();
        row.insert("id".into(), super::CanonValue::Text(id.clone()));
        rows.push(row);
    }
    snapshot.tables.insert("survivors".into(), rows);
    if let Some(decision) = decision {
        let mut row = super::LogicalRow::new();
        row.insert("decision".into(), super::CanonValue::Text(decision.into()));
        snapshot.tables.insert("decision".into(), vec![row]);
    }
    snapshot.normalize();
    snapshot
}

/// A replay adapter executing a seeded public SQLite transaction.
#[derive(Default)]
pub struct SessionStore {
    state: super::LogicalSnapshot,
}
impl super::StoreAdapter for SessionStore {
    type Op = Op;
    fn apply(&mut self, op: &Op) -> Result<serde_json::Value, String> {
        let (decision, survivors) = match op {
            Op::Release {
                direct,
                payloads,
                edges,
            } => (None, release(direct, payloads, edges)?),
            Op::Family {
                family,
                rows,
                pinned,
            } => {
                let (decision, survivors) = family_result(family, rows, pinned)?;
                (Some(decision), survivors)
            }
        };
        self.state = result_snapshot(decision.as_deref(), &survivors);
        Ok(serde_json::Value::Null)
    }
    fn snapshot(&self) -> Result<super::LogicalSnapshot, String> {
        Ok(self.state.clone())
    }
}

/// A live Lean relation for the same projected operations.
pub struct SessionOracle<'a> {
    oracle: &'a Path,
    state: super::LogicalSnapshot,
}
impl super::RelOracle for SessionOracle<'_> {
    type Op = Op;
    fn apply(&mut self, op: &Op) -> Result<serde_json::Value, String> {
        let (decision, survivors) = match op {
            Op::Release {
                direct,
                payloads,
                edges,
            } => {
                let (survivors, projection) = release_projected(direct, payloads, edges)?;
                (
                    None,
                    oracle_release(self.oracle, &projection, Some(&survivors))?,
                )
            }
            Op::Family {
                family,
                rows,
                pinned,
            } => {
                let (_, _, tbl) = family_projected(family, rows, pinned)?;
                let (decision, survivors) =
                    oracle_family(self.oracle, family, &tbl).map_err(|e| format!("oracle: {e}"))?;
                (Some(decision), survivors)
            }
        };
        self.state = result_snapshot(decision.as_deref(), &survivors);
        Ok(serde_json::Value::Null)
    }
    fn snapshot(&self) -> super::LogicalSnapshot {
        self.state.clone()
    }
}

/// Generate live-oracle verified transcripts replayable without an oracle.
pub fn generate(root: &Path, oracle: &Path) -> Result<(), String> {
    use super::{RelOracle, StoreAdapter};
    let operations = vec![
        Op::Release {
            direct: vec![],
            payloads: vec![],
            edges: vec![],
        },
        Op::Release {
            direct: vec![],
            payloads: vec![1, 2],
            edges: vec![(1, 2)],
        },
        Op::Release {
            direct: vec![1],
            payloads: vec![1, 2, 3],
            edges: vec![(1, 2), (2, 3)],
        },
        Op::Release {
            direct: vec![],
            payloads: vec![1, 2],
            edges: vec![(1, 2), (2, 1)],
        },
        Op::Release {
            direct: vec![2],
            payloads: vec![1, 2, 3],
            edges: vec![(1, 2), (2, 3)],
        },
        Op::Family {
            family: vec![1],
            rows: vec![(1, false, None)],
            pinned: vec![],
        },
        Op::Family {
            family: vec![1],
            rows: vec![(1, false, None)],
            pinned: vec![1],
        },
        Op::Family {
            family: vec![1],
            rows: vec![(1, true, None)],
            pinned: vec![],
        },
        Op::Family {
            family: vec![1],
            rows: vec![(1, false, None), (2, false, Some(1))],
            pinned: vec![],
        },
        Op::Family {
            family: vec![1, 2],
            rows: vec![(1, false, None), (2, false, Some(1))],
            pinned: vec![],
        },
    ];
    let mut lines = String::new();
    for (index, op) in operations.into_iter().enumerate() {
        let mut store = SessionStore::default();
        let mut model = SessionOracle {
            oracle,
            state: super::LogicalSnapshot::default(),
        };
        let actual = store.apply(&op);
        let expected = model.apply(&op);
        let actual_state = store.snapshot()?;
        let expected_state = model.snapshot();
        if actual != expected || actual_state != expected_state {
            return Err(format!(
                "session sequence {index}: store={actual:?} oracle={expected:?} store_state={actual_state:?} oracle_state={expected_state:?}"
            ));
        }
        let transcript = super::transcript::Transcript {
            seed: index.to_string(),
            starting_fixture: Some(serde_json::to_string(&op).map_err(|e| e.to_string())?),
            steps: vec![super::transcript::Step {
                op,
                error: expected.err(),
                snapshot: expected_state,
                divergence: None,
            }],
        };
        lines.push_str(&serde_json::to_string(&transcript).map_err(|e| e.to_string())?);
        lines.push('\n');
    }
    let dir = root.join("testdata/formal/storediff");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let manifest = json!({"store":"session", "sequences":10, "sha256":crate::manifest::sha256(lines.as_bytes()), "coverage":"payload release and family deletion", "excludedOps": [
        {"name":"executeDiscard", "reason":"The destructive branch requires ExclusiveRootAuthority, which cannot be constructed through the public API; the no-authority rejection is covered by migration admission tests"},
        {"name":"reopenOrphanSidecars", "reason":"The destructive branch requires ExclusiveRootAuthority, which cannot be constructed through the public API; without authority schema::open rejects orphan sidecars"},
        {"name":"GitRecoveryEvidence.attributedCommit/uncertain", "reason":"Authenticated Git evidence is external to the transaction projection"},
        {"name":"GitRecoveryBinding.revision", "reason":"No persisted binding revision column; workflow_id is a test surrogate"},
        {"name":"gitRecoveryAdmission.activeClaim", "reason":"Lean checks an existing active claim; adopt_recovery creates the claim, so settlement uses the post-adoption fence"}
    ]});
    std::fs::write(dir.join("session.jsonl"), lines).map_err(|e| e.to_string())?;
    std::fs::write(
        dir.join("session.manifest.json"),
        format!(
            "{}\n",
            crate::storediff::transcript::manifest_json(manifest).map_err(|e| e.to_string())?
        ),
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

fn oracle_family(
    oracle: &Path,
    family: &[u64],
    tbl: &[serde_json::Value],
) -> Result<(String, Vec<String>), String> {
    let pool = OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
        .map_err(|e| e.to_string())?;
    let mut request = OracleRequest {
        id: 0,
        module: "Core.SessionStore".into(),
        function: "decideFamilyDeletion".into(),
        args: json!({"family":family.iter().map(u64::to_string).collect::<Vec<_>>(), "tbl":tbl}),
    };
    let query = |request: &OracleRequest| -> Result<serde_json::Value, String> {
        match pool.request(request).map_err(|e| e.to_string())? {
            OracleReply::Ok { result, .. } => Ok(result),
            OracleReply::Err { error, .. } => Err(error.to_string()),
        }
    };
    let decision = query(&request)?
        .get("kind")
        .and_then(serde_json::Value::as_str)
        .ok_or("malformed family decision")?
        .to_owned();
    request.id = 1;
    request.function = "deleteFamily".into();
    let deleted = query(&request)?;
    if decision == "allowed" {
        request.id = 2;
        request.function = "eraseFamily".into();
        if query(&request)? != deleted {
            return Err("deleteFamily and eraseFamily disagree on allowed family".into());
        }
    }
    let mut survivors = deleted
        .as_array()
        .ok_or("malformed family result")?
        .iter()
        .map(|row| {
            row.get(0)
                .and_then(serde_json::Value::as_str)
                .map(str::to_owned)
                .ok_or("malformed family row".to_owned())
        })
        .collect::<Result<Vec<_>, _>>()?;
    survivors.sort();
    Ok((decision, survivors))
}

/// Compare family deletion for snapshots whose references are parent links.
/// A veto is observed through the unchanged durable table.
pub fn compare_family(
    oracle: &Path,
    family: &[u64],
    rows: &[(u64, bool, Option<u64>)],
    pinned: &[u64],
) -> Result<(), String> {
    let (decision, actual, tbl) = family_projected(family, rows, pinned)?;
    let (expected_decision, expected) = oracle_family(oracle, family, &tbl)?;
    if decision != expected_decision || actual != expected {
        return Err(format!(
            "family differs: store={decision:?} {actual:?} oracle={expected_decision:?} {expected:?}"
        ));
    }
    Ok(())
}

/// Execute family deletion against a newly seeded SQLite store.
pub fn family_result(
    family: &[u64],
    rows: &[(u64, bool, Option<u64>)],
    pinned: &[u64],
) -> Result<(String, Vec<String>), String> {
    let (decision, survivors, _) = family_projected(family, rows, pinned)?;
    Ok((decision, survivors))
}

fn family_projected(
    family: &[u64],
    rows: &[(u64, bool, Option<u64>)],
    pinned: &[u64],
) -> Result<(String, Vec<String>, Vec<serde_json::Value>), String> {
    use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
    let root = tempfile::tempdir().map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
    }
    let path = root.path().canonicalize().map_err(|e| e.to_string())?;
    let db = noko_store_sqlite::schema::open(&path).map_err(|e| e.to_string())?;
    let store = noko_store_sqlite::session::SqliteStore::from_database(db);
    let now = chrono::DateTime::parse_from_rfc3339("2026-01-01T00:00:00Z")
        .map_err(|e| e.to_string())?
        .to_utc();
    let tbl = store
        .transaction(|tx| {
            for (id, running, parent) in rows {
                let session = SessionId::new(id.to_string())
                    .map_err(|_| noko_session::store::StoreError::InvalidId)?;
                let snapshot = SessionSnapshot {
                    session_id: session.clone(),
                    root_session_id: session,
                    parent_session_id: parent
                        .map(|v| SessionId::new(v.to_string()))
                        .transpose()
                        .map_err(|_| noko_session::store::StoreError::InvalidId)?,
                    workflow_id: noko_workflow::model::WorkflowId::new("workflow")
                        .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?,
                    status: if *running {
                        SessionStatus::Running
                    } else {
                        SessionStatus::Completed
                    },
                    failure_kind: None,
                    current_step_id: None,
                    created_at: now,
                    updated_at: now,
                    executions: vec![],
                    messages: vec![],
                    variables: json!({}),
                    recovery_lineage: None,
                    metadata: json!({}),
                };
                noko_store_sqlite::session::save(tx, &snapshot)?;
            }
            for id in pinned {
                tx.connection()
                    .execute(
                        "INSERT INTO definition_pins(session_id,version_id) VALUES (?1,1)",
                        params![id.to_string()],
                    )
                    .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            }
            let c = tx.connection();
            let mut stmt = c.prepare("SELECT session_id, parent_session_id, EXISTS(SELECT 1 FROM definition_pins p WHERE p.session_id = s.session_id) FROM workflow_runtime_snapshots s ORDER BY session_id").map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?, r.get::<_, i64>(2).map(|v| v != 0)?))).map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?.collect::<Result<Vec<_>, _>>().map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let mut table = Vec::new();
            for (id, parent, pinned) in rows {
                let session_id = SessionId::new(id.clone()).map_err(|_| noko_session::store::StoreError::InvalidId)?;
                let snapshot = noko_store_sqlite::session::load(tx, &session_id)?;
                table.push(json!([id, {"running": snapshot.status == SessionStatus::Running, "pinned": pinned, "references": parent.into_iter().collect::<Vec<_>>()}]));
            }
            Ok(table)
        })
        .map_err(|e| e.to_string())?;
    let ids: Vec<_> = family
        .iter()
        .map(|id| SessionId::new(id.to_string()).map_err(|e| e.to_string()))
        .collect::<Result<_, _>>()?;
    let delete = store.transaction(|tx| noko_store_sqlite::payload::delete_family(tx, &ids));
    if let Err(e) = &delete
        && !matches!(
            e,
            noko_session::store::StoreError::FamilyDeletionBlocked { .. }
        )
    {
        return Err(format!("delete family: {e}"));
    }
    let actual: Vec<String> = store
        .transaction(|tx| {
            let mut stmt = tx
                .connection()
                .prepare("SELECT session_id FROM workflow_runtime_snapshots ORDER BY session_id")
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            let result = stmt
                .query_map([], |row| row.get(0))
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            Ok(result)
        })
        .map_err(|e| e.to_string())?;
    let actual_decision = match &delete {
        Ok(_) => "allowed",
        Err(noko_session::store::StoreError::FamilyDeletionBlocked { reason })
            if reason == "running" =>
        {
            "blockedRunning"
        }
        Err(noko_session::store::StoreError::FamilyDeletionBlocked { reason })
            if reason == "pinned" =>
        {
            "blockedPinned"
        }
        Err(noko_session::store::StoreError::FamilyDeletionBlocked { reason })
            if reason == "externally referenced" =>
        {
            "blockedExternalRef"
        }
        Err(e) => return Err(format!("unexpected deletion error: {e}")),
    };
    Ok((actual_decision.to_owned(), actual, tbl))
}
