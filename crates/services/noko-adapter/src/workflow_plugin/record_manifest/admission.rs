use super::{
    Keys, Object, Value, acknowledgements, entries, invalid, key, matches_ack, selected, text,
    version,
};
use noko_session::AdapterError;
use serde_json::json;
use std::collections::HashMap;

fn bound(v: Option<&Value>, default: u64, max: u64) -> Result<usize, AdapterError> {
    let n = match v {
        None => default,
        Some(v) => v.as_u64().ok_or_else(invalid)?,
    };
    if !(1..=max).contains(&n) {
        return Err(invalid());
    }
    usize::try_from(n).map_err(|_| invalid())
}
pub(super) fn select(v: &Object, rows: &[Value], all: &Keys) -> Result<Value, AdapterError> {
    let max = bound(v.get("maximumItems"), 40, 10_000)?;
    let limit = bound(v.get("maximumBytes"), 1_000_000, 8_000_000)?;
    if limit < 2 {
        return Err(invalid());
    }
    let by_key: HashMap<_, _> = rows.iter().map(|r| (key(r), r)).collect();
    let ack = acknowledgements(v.get("acknowledged"))?;
    let priority = if let Some(p) = v.get("priority") {
        entries(Some(p))?
    } else {
        Vec::new()
    };
    let examined = super::keys(v.get("examinedKeys"), Some(all.clone()))?;
    if !examined.is_subset(all) {
        return Err(invalid());
    }
    let mut available = HashMap::new();
    let bodies = v
        .get("available")
        .and_then(Value::as_array)
        .filter(|a| a.len() <= 10_000)
        .ok_or_else(invalid)?;
    for body in bodies {
        let o = body
            .as_object()
            .filter(|o| o.len() == 3 && o.contains_key("payload"))
            .ok_or_else(invalid)?;
        let k = text(o.get("key").ok_or_else(invalid)?)?;
        let ver = text(o.get("version").ok_or_else(invalid)?)?;
        let payload = o.get("payload").ok_or_else(invalid)?;
        if by_key.get(k).is_none_or(|r| version(r) != ver) || available.insert(k, payload).is_some()
        {
            return Err(invalid());
        }
    }
    let handled = selected(rows, |r| matches_ack(r, &ack));
    let candidates = selected(rows, |r| !matches_ack(r, &ack));
    let reusable = priority.iter().all(|r| {
        by_key
            .get(key(r))
            .is_some_and(|current| !matches_ack(current, &ack) && *current == r)
    });
    let preferred = if reusable { priority } else { Vec::new() };
    let preferred_keys: Keys = preferred.iter().map(|r| key(r).to_owned()).collect();
    let ordered = preferred.iter().chain(
        candidates
            .iter()
            .filter(|r| !preferred_keys.contains(key(r))),
    );
    let mut admitted = Vec::new();
    let mut records = Vec::new();
    let mut unavailable = Vec::new();
    let mut oversized = Vec::new();
    let mut bytes = 2usize;
    for row in ordered {
        let k = key(row);
        let Some(payload) = available.get(k) else {
            if examined.contains(k) {
                unavailable.push(k.to_owned());
            }
            continue;
        };
        let size = serde_json::to_vec(payload).map_err(|_| invalid())?.len();
        if size + 2 > limit {
            oversized.push(k.to_owned());
            continue;
        }
        let charge = size + usize::from(!records.is_empty());
        if admitted.len() >= max || bytes + charge > limit {
            continue;
        }
        admitted.push(row.clone());
        records.push((*payload).clone());
        bytes += charge;
    }
    let admitted_keys: Keys = admitted.iter().map(|r| key(r).to_owned()).collect();
    Ok(
        json!({"admitted":admitted, "records":records, "deferred":selected(&candidates, |r| !admitted_keys.contains(key(r))), "handled":handled, "unavailableKeys":unavailable, "oversizedKeys":oversized}),
    )
}
