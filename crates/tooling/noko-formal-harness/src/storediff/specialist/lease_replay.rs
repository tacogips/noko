use super::*;

/// Operations covered by the initial replayable specialist lease fixture.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum LeaseOp {
    Takeover { now: i64 },
    Renew { generation: i64, stale_after: i64 },
    Release { generation: i64 },
}

fn lease_snapshot(value: (Option<&str>, i64, i64)) -> crate::storediff::LogicalSnapshot {
    let mut snapshot = projection::empty_snapshot();
    let rows = std::iter::once(value)
        .map(|(holder, generation, stale)| {
            let mut row = crate::storediff::LogicalRow::new();
            row.insert(
                "holder".into(),
                holder.map_or(crate::storediff::CanonValue::Null, |holder| {
                    crate::storediff::CanonValue::Text(holder.into())
                }),
            );
            row.insert(
                "generation".into(),
                crate::storediff::CanonValue::Int(generation.to_string()),
            );
            row.insert(
                "stale_after".into(),
                crate::storediff::CanonValue::Int(stale.to_string()),
            );
            row
        })
        .collect();
    snapshot.tables.insert("service_leases".into(), rows);
    snapshot
}

/// A durable seeded lease fixture, retaining its temporary database for replay.
pub struct LeaseStore {
    _root: tempfile::TempDir,
    db: noko_store_sqlite::SqliteStore,
}
impl LeaseStore {
    /// Create the fixture used by the lease transcripts.
    pub fn new() -> Result<Self, String> {
        let root = tempfile::tempdir().map_err(|e| format!("store: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
                .map_err(|e| format!("store: {e}"))?;
        }
        let path = root
            .path()
            .canonicalize()
            .map_err(|e| format!("store: {e}"))?;
        let db = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&path).map_err(|e| format!("store: {e}"))?,
        );
        let store = SqliteSpecialistStore::new(&db);
        store.init_schema().map_err(|e| format!("store: {e}"))?;
        let time =
            |n| DateTime::from_timestamp(n, 0).ok_or_else(|| "store: invalid time".to_owned());
        store
            .acquire_lease("service", "a", time(1)?, time(3)?)
            .map_err(|e| format!("store: {e}"))?
            .ok_or("store: could not seed lease")?;
        Ok(Self { _root: root, db })
    }
}
impl crate::storediff::StoreAdapter for LeaseStore {
    type Op = LeaseOp;
    fn apply(&mut self, op: &LeaseOp) -> Result<Value, String> {
        let store = SqliteSpecialistStore::new(&self.db);
        let accepted = match *op {
            LeaseOp::Takeover { now } => {
                let now = DateTime::from_timestamp(now, 0).ok_or("store: invalid time")?;
                let stale = DateTime::from_timestamp(3, 0).ok_or("store: invalid time")?;
                store
                    .acquire_lease("service", "a", now, stale)
                    .map_err(|e| format!("store: {e}"))?
                    .is_some()
            }
            LeaseOp::Renew {
                generation,
                stale_after,
            } => {
                let time = DateTime::from_timestamp(stale_after, 0).ok_or("store: invalid time")?;
                store
                    .renew_lease("service", "a", generation, time)
                    .map_err(|e| format!("store: {e}"))?
            }
            LeaseOp::Release { generation } => store
                .release_lease("service", "a", generation)
                .map_err(|e| format!("store: {e}"))?,
        };
        if accepted {
            Ok(Value::Null)
        } else {
            Err("lease_fence".into())
        }
    }
    fn snapshot(&self) -> Result<crate::storediff::LogicalSnapshot, String> {
        projection::store_snapshot(&self.db)
    }
}

struct LeaseOracle {
    pool: OraclePool,
    lease: Option<(String, i64, i64)>,
    released: Option<(i64, i64)>,
}
impl crate::storediff::RelOracle for LeaseOracle {
    type Op = LeaseOp;
    fn apply(&mut self, op: &LeaseOp) -> Result<Value, String> {
        let Some((holder, generation, stale)) = &self.lease else {
            return Err("oracle: lease entry requires an existing lease".into());
        };
        let lease = json!({"holder":holder,"generation":generation.to_string(),"staleAfter":stale.to_string()});
        let result = match *op {
            LeaseOp::Takeover { now } => {
                let result = query(
                    &self.pool,
                    "takeoverLease",
                    json!({"now":now.to_string(),"newHolder":"a","lease":lease}),
                )?;
                if result.is_null() {
                    return Err("lease_fence".into());
                }
                result
            }
            LeaseOp::Renew {
                generation,
                stale_after,
            } => query(
                &self.pool,
                "renewLease",
                json!({"gen":generation.to_string(),"staleAfter":stale_after.to_string(),"lease":lease}),
            )?,
            LeaseOp::Release { generation } => query(
                &self.pool,
                "releaseLease",
                json!({"gen":generation.to_string(),"lease":lease}),
            )?,
        };
        if !matches!(op, LeaseOp::Takeover { .. }) && result == lease {
            return Err("lease_fence".into());
        }
        self.lease = if result.is_null() {
            self.released = Some((*generation, *stale));
            None
        } else {
            let field = |name: &str| {
                result[name]
                    .as_str()
                    .ok_or_else(|| format!("oracle: missing lease {name}"))
            };
            Some((
                field("holder")?.to_owned(),
                field("generation")?
                    .parse()
                    .map_err(|e| format!("oracle: {e}"))?,
                field("staleAfter")?
                    .parse()
                    .map_err(|e| format!("oracle: {e}"))?,
            ))
        };
        Ok(Value::Null)
    }
    fn snapshot(&self) -> crate::storediff::LogicalSnapshot {
        let (holder, generation, stale) = match &self.lease {
            Some((holder, generation, stale)) => (Some(holder.as_str()), *generation, *stale),
            None => {
                let (generation, stale) =
                    self.released.expect("released lease retains its metadata");
                (None, generation, stale)
            }
        };
        lease_snapshot((holder, generation, stale))
    }
}

/// Generate a limited lease-only corpus from independent SQLite and Lean runs.
/// Other specialist operations remain outside this replay corpus.
pub fn generate(root: &Path, oracle: &Path) -> Result<(), String> {
    use crate::storediff::{RelOracle, StoreAdapter};
    let ops = [
        LeaseOp::Takeover { now: 3 },
        LeaseOp::Takeover { now: 4 },
        LeaseOp::Renew {
            generation: 1,
            stale_after: 5,
        },
        LeaseOp::Renew {
            generation: 2,
            stale_after: 5,
        },
        LeaseOp::Release { generation: 1 },
        LeaseOp::Release { generation: 2 },
    ];
    let mut store = LeaseStore::new()?;
    let mut model = LeaseOracle {
        pool: OraclePool::new(oracle.to_path_buf(), vec![], 1, Duration::from_secs(30))
            .map_err(|e| format!("oracle: {e}"))?,
        lease: Some(("a".into(), 1, 3)),
        released: None,
    };
    let mut steps = Vec::new();
    for op in ops {
        let before = store.snapshot()?;
        let full_before = super::snapshot(&store.db)?;
        let actual = store.apply(&op);
        let expected = model.apply(&op);
        let after = store.snapshot()?;
        let modeled = model.snapshot();
        if actual != expected
            || after != modeled
            || (actual.is_err() && (after != before || super::snapshot(&store.db)? != full_before))
        {
            return Err(format!(
                "lease replay mismatch: {actual:?} {expected:?} {after:?} {modeled:?}"
            ));
        }
        steps.push(crate::storediff::transcript::Step {
            op,
            error: expected.err(),
            snapshot: modeled,
            divergence: None,
        });
    }
    let transcript = crate::storediff::transcript::Transcript {
        seed: "lease-1".into(),
        starting_fixture: Some("service lease a generation 1 stale at 3".into()),
        steps,
    };
    let lines = format!(
        "{}\n",
        serde_json::to_string(&transcript).map_err(|e| e.to_string())?
    );
    let dir = root.join("testdata/formal/storediff");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let manifest = json!({"store":"specialist","sequences":1,"sha256":crate::manifest::sha256(lines.as_bytes()),"coverage":"lease takeover, renewal and release only","incomplete":true});
    std::fs::write(dir.join("specialist.jsonl"), lines).map_err(|e| e.to_string())?;
    std::fs::write(
        dir.join("specialist.manifest.json"),
        format!(
            "{}\n",
            crate::storediff::transcript::manifest_json(manifest).map_err(|e| e.to_string())?
        ),
    )
    .map_err(|e| e.to_string())?;
    super::append_dispatch(root, oracle)?;
    super::append_delivery(root, oracle)?;
    super::append_task(root, oracle)?;
    Ok(())
}
