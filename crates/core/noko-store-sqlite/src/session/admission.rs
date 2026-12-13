//! Internal persistence for host-admitted execution data.
use super::{Tx, backend};
use noko_session::{model::SessionId, store::StoreError};
use noko_sqlitex::turso::{OptionalExtension, params};
use serde_json::Value;

const FORMAT_VERSION: i64 = 1;
const MAX_ADMISSION_BYTES: usize = 8 * 1024 * 1024;
// Serde JSON starts its remaining-depth counter at 128 and rejects the
// container that reduces it to zero. Count the required root object too.
const MAX_CONTAINER_DEPTH: usize = 127;

pub(crate) fn encode(admission: &Value) -> Result<Vec<u8>, StoreError> {
    if !is_valid(admission) {
        return Err(invalid());
    }
    // Stored text is matched by json_extract in SQL, so its key order must not
    // depend on `serde_json/preserve_order`.
    let mut admission = admission.clone();
    admission.sort_all_objects();
    let bytes = serde_json::to_vec(&admission).map_err(|_| invalid())?;
    if bytes.len() > MAX_ADMISSION_BYTES {
        return Err(invalid());
    }
    Ok(bytes)
}

pub(crate) fn insert(tx: &Tx<'_>, id: &SessionId, bytes: &[u8]) -> Result<(), StoreError> {
    tx.connection()
        .execute(
            "INSERT INTO workflow_execution_admissions(session_id,version,admission_json) VALUES(?1,?2,?3)",
            params![id.as_str(), FORMAT_VERSION, bytes],
        )
        .map_err(backend)?;
    Ok(())
}

/// True when the admission record belongs to a Work attempt (kind starts with
/// `work`: workStart, workTakeover, ...). The one Work-ownership predicate.
pub fn is_work_owned(admission: &Value) -> bool {
    admission
        .get("kind")
        .and_then(Value::as_str)
        .is_some_and(|kind| kind.starts_with("work"))
}

pub(crate) fn read(tx: &Tx<'_>, id: &SessionId) -> Result<Option<Value>, StoreError> {
    let stored: Option<(i64, Vec<u8>)> = tx
        .connection()
        .query_row(
            "SELECT version,admission_json FROM workflow_execution_admissions WHERE session_id=?1",
            params![id.as_str()],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(backend)?;
    stored
        .map(|(version, bytes)| {
            if version != FORMAT_VERSION || bytes.len() > MAX_ADMISSION_BYTES {
                return Err(invalid());
            }
            let value: Value = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
            if !is_valid(&value) {
                return Err(invalid());
            }
            Ok(value)
        })
        .transpose()
}

pub(super) fn copy(
    tx: &Tx<'_>,
    source: &SessionId,
    destination: &SessionId,
) -> Result<(), StoreError> {
    tx.connection()
        .execute(
            "INSERT INTO workflow_execution_admissions(session_id,version,admission_json)
             SELECT ?2,version,admission_json FROM workflow_execution_admissions WHERE session_id=?1",
            params![source.as_str(), destination.as_str()],
        )
        .map_err(backend)?;
    Ok(())
}

fn is_valid(admission: &Value) -> bool {
    admission.is_object() && within_depth(admission, MAX_CONTAINER_DEPTH)
}

fn within_depth(value: &Value, remaining: usize) -> bool {
    match value {
        Value::Array(items) => remaining
            .checked_sub(1)
            .is_some_and(|next| items.iter().all(|item| within_depth(item, next))),
        Value::Object(fields) => remaining
            .checked_sub(1)
            .is_some_and(|next| fields.values().all(|item| within_depth(item, next))),
        _ => true,
    }
}

fn invalid() -> StoreError {
    StoreError::InvalidHistory("invalid execution admission record".into())
}

#[cfg(test)]
mod order_tests {
    #[test]
    fn encoded_admission_has_sorted_keys() {
        let admission = serde_json::json!({"z": 1, "a": {"y": 2, "b": 3}});
        assert_eq!(
            super::encode(&admission).unwrap(),
            br#"{"a":{"b":3,"y":2},"z":1}"#
        );
    }
}
