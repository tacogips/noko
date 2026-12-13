use chrono::{DateTime, Duration, Utc};
use noko_sqlitex::turso::params;
use ring::digest::{SHA256, digest};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MonitorDecision {
    AwaitingBinding,
    Proceed,
    Cancel,
    Reject,
}

#[must_use]
pub fn decide_monitor_poll(
    cancel_requested: bool,
    token_matches: bool,
    bound: bool,
) -> MonitorDecision {
    if !token_matches {
        MonitorDecision::Reject
    } else if !bound {
        MonitorDecision::AwaitingBinding
    } else if cancel_requested {
        MonitorDecision::Cancel
    } else {
        MonitorDecision::Proceed
    }
}

#[must_use]
pub fn hash_monitor_token(token: &[u8]) -> [u8; 32] {
    let mut hash = [0; 32];
    hash.copy_from_slice(digest(&SHA256, token).as_ref());
    hash
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ObservationFreshness {
    Fresh,
    Stale,
    Unavailable,
}

#[must_use]
pub fn classify_observation(
    observed_at: Option<DateTime<Utc>>,
    now: DateTime<Utc>,
) -> ObservationFreshness {
    match observed_at {
        None => ObservationFreshness::Unavailable,
        Some(observed) if observed > now => ObservationFreshness::Unavailable,
        Some(observed) if now.signed_duration_since(observed) <= Duration::seconds(300) => {
            ObservationFreshness::Fresh
        }
        Some(_) => ObservationFreshness::Stale,
    }
}

pub fn init_monitor_schema_tx(
    tx: &mut noko_store_sqlite::Tx<'_>,
) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute_batch(
        "CREATE TABLE IF NOT EXISTS specialist_monitors (
        dispatch_id TEXT PRIMARY KEY, token_hash BLOB NOT NULL, heartbeat_at TEXT
    );",
    )
}

pub fn create_monitor_tx(
    tx: &mut noko_store_sqlite::Tx<'_>,
    dispatch_id: &str,
    token: &[u8],
) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute(
        "INSERT INTO specialist_monitors(dispatch_id,token_hash) VALUES(?1,?2)",
        noko_sqlitex::turso::params![dispatch_id, hash_monitor_token(token).as_slice()],
    )?;
    Ok(())
}

pub fn poll_monitor_tx(
    tx: &mut noko_store_sqlite::Tx<'_>,
    dispatch_id: &str,
    token: &[u8],
    now: DateTime<Utc>,
) -> Result<MonitorDecision, noko_sqlitex::turso::SqlitexError> {
    use noko_sqlitex::turso::OptionalExtension;
    let row: Option<(Vec<u8>,bool,bool)> = tx.connection().query_row(
        "SELECT m.token_hash,d.launch_phase>=2,t.state='cancel_requested' FROM specialist_monitors m JOIN specialist_dispatches d ON d.dispatch_id=m.dispatch_id JOIN specialist_tasks t ON t.task_id=d.task_id WHERE m.dispatch_id=?1",
        params![dispatch_id], |r| Ok((r.get(0)?,r.get::<_, i64>(1).map(|v| v != 0)?,r.get::<_, i64>(2).map(|v| v != 0)?)),
    ).optional()?;
    let Some((hash, bound, cancel)) = row else {
        return Ok(MonitorDecision::Reject);
    };
    let supplied = hash_monitor_token(token);
    let expected_key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &hash);
    let supplied_key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &supplied);
    let proof = ring::hmac::sign(&supplied_key, b"noko-specialist-monitor");
    let matches = hash.len() == supplied.len()
        && ring::hmac::verify(&expected_key, b"noko-specialist-monitor", proof.as_ref()).is_ok();
    let decision = decide_monitor_poll(cancel, matches, bound);
    if matches && bound {
        tx.connection().execute(
            "UPDATE specialist_monitors SET heartbeat_at=?2 WHERE dispatch_id=?1",
            noko_sqlitex::turso::params![dispatch_id, crate::router::format_utc_seconds(now)],
        )?;
    }
    Ok(decision)
}
