use std::collections::{BTreeSet, HashMap, HashSet};

use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde_json::{Map, Value, json};

mod admission;

type Object = Map<String, Value>;
type Keys = BTreeSet<String>;
const LIMIT: usize = 64 * 1024 * 1024 - 8192;
fn invalid() -> AdapterError {
    AdapterError("invalid record-manifest metadata or recovery partition".into())
}
fn text(value: &Value) -> Result<&str, AdapterError> {
    value
        .as_str()
        .filter(|s| !s.is_empty() && s.len() <= 1024 && !s.chars().any(|c| (c as u32) < 32))
        .ok_or_else(invalid)
}
fn entries(value: Option<&Value>) -> Result<Vec<Value>, AdapterError> {
    let rows = value
        .and_then(Value::as_array)
        .filter(|v| v.len() <= 10_000)
        .ok_or_else(invalid)?;
    let mut seen = HashSet::new();
    for row in rows {
        let o = row
            .as_object()
            .filter(|o| o.len() == 3 && o.contains_key("value"))
            .ok_or_else(invalid)?;
        let key = text(o.get("key").ok_or_else(invalid)?)?;
        text(o.get("version").ok_or_else(invalid)?)?;
        if !seen.insert(key) {
            return Err(invalid());
        }
    }
    Ok(rows.clone())
}
fn key(row: &Value) -> &str {
    row["key"].as_str().unwrap_or_default()
}
fn version(row: &Value) -> &str {
    row["version"].as_str().unwrap_or_default()
}
fn keys(value: Option<&Value>, default: Option<Keys>) -> Result<Keys, AdapterError> {
    let Some(value) = value else {
        return default.ok_or_else(invalid);
    };
    let rows = value
        .as_array()
        .filter(|v| v.len() <= 10_000)
        .ok_or_else(invalid)?;
    let mut result = Keys::new();
    for row in rows {
        if !result.insert(text(row)?.to_owned()) {
            return Err(invalid());
        }
    }
    Ok(result)
}
fn acknowledgements(value: Option<&Value>) -> Result<HashMap<String, String>, AdapterError> {
    let Some(value) = value else {
        return Ok(HashMap::new());
    };
    let rows = value
        .as_array()
        .filter(|v| v.len() <= 10_000)
        .ok_or_else(invalid)?;
    let mut result = HashMap::new();
    for row in rows {
        let o = row
            .as_object()
            .filter(|o| o.len() == 2)
            .ok_or_else(invalid)?;
        let k = text(o.get("key").ok_or_else(invalid)?)?;
        let v = text(o.get("version").ok_or_else(invalid)?)?;
        if result.insert(k.to_owned(), v.to_owned()).is_some() {
            return Err(invalid());
        }
    }
    Ok(result)
}
fn matches_ack(row: &Value, ack: &HashMap<String, String>) -> bool {
    ack.get(key(row)).is_some_and(|v| v == version(row))
}
fn selected(rows: &[Value], pred: impl Fn(&Value) -> bool) -> Vec<Value> {
    rows.iter().filter(|v| pred(v)).cloned().collect()
}
fn partition(v: &Object, rows: &[Value], all: &Keys) -> Result<Value, AdapterError> {
    let available = keys(v.get("availableKeys"), None)?;
    let oversized = keys(v.get("oversizedKeys"), Some(Keys::new()))?;
    let selection = keys(v.get("selectedKeys"), Some(all.clone()))?;
    let unavailable = keys(v.get("unavailableAcknowledgedKeys"), Some(Keys::new()))?;
    let ack = acknowledgements(v.get("acknowledged"))?;
    if !selection.is_subset(all)
        || !available.is_subset(&selection)
        || !oversized.is_subset(&selection)
        || !available.is_disjoint(&oversized)
        || !unavailable.is_subset(all)
    {
        return Err(invalid());
    }
    let missing = |row: &Value| {
        selection.contains(key(row))
            && !available.contains(key(row))
            && !oversized.contains(key(row))
    };
    let pending = selected(rows, |r| missing(r) && !matches_ack(r, &ack));
    Ok(
        json!({"available": selected(rows, |r| available.contains(key(r))), "pending":pending, "acknowledgedMissing": selected(rows, |r| matches_ack(r, &ack) && (missing(r) || (!selection.contains(key(r)) && unavailable.contains(key(r))))), "oversized":selected(rows, |r| oversized.contains(key(r))), "needsRecovery": !pending.is_empty()}),
    )
}
fn recover(v: &Object, rows: &[Value], all: &Keys) -> Result<Value, AdapterError> {
    if v.get("context").is_none() || v.get("context") != v.get("expectedContext") {
        return Err(invalid());
    }
    let requested = keys(v.get("requestedKeys"), None)?;
    let returned = keys(v.get("returnedKeys"), None)?;
    let pending = keys(v.get("pendingKeys"), None)?;
    let available = keys(v.get("availableKeys"), None)?;
    let unavailable = keys(v.get("unavailableAcknowledgedKeys"), Some(Keys::new()))?;
    let ack = acknowledgements(v.get("acknowledged"))?;
    let union = |a: &Keys, b: &Keys| a.union(b).cloned().collect::<Keys>();
    if !requested.is_subset(all)
        || !returned.is_disjoint(&pending)
        || union(&returned, &pending) != requested
        || !returned.is_subset(&available)
        || !available.is_disjoint(&pending)
        || !available.is_disjoint(&unavailable)
        || !pending.is_disjoint(&unavailable)
        || union(&union(&available, &pending), &unavailable) != *all
        || rows
            .iter()
            .any(|r| unavailable.contains(key(r)) && !matches_ack(r, &ack))
    {
        return Err(invalid());
    }
    if v.contains_key("attemptedKeys") || v.contains_key("deferredKeys") {
        let attempted = keys(v.get("attemptedKeys"), None)?;
        let deferred = keys(v.get("deferredKeys"), None)?;
        if !attempted.is_disjoint(&deferred)
            || union(&attempted, &deferred) != requested
            || !returned.is_subset(&attempted)
            || !deferred.is_subset(&pending)
        {
            return Err(invalid());
        }
    }
    Ok(
        json!({"retainedPending":selected(rows, |r| pending.contains(key(r))), "retainedAcknowledged":selected(rows, |r| unavailable.contains(key(r))), "coveredKeys":available, "pendingKeys":pending, "hasProgress":!returned.is_empty()}),
    )
}
pub(super) fn execute(
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
        return Err(invalid());
    }
    let mut config = super::data::render_config(
        "noko/record-manifest",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    let postprocess = config.remove("postprocess");
    if let Some(steps) = &postprocess {
        super::data::transform_select::validate_postprocess(steps)?;
    }
    if config.len() != 2 {
        return Err(invalid());
    }
    let action = config
        .get("action")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(invalid)?;
    let value = config
        .get("value")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    let fields: &[&str] = match action {
        "partition" => &[
            "availableKeys",
            "oversizedKeys",
            "acknowledged",
            "selectedKeys",
            "unavailableAcknowledgedKeys",
        ],
        "merge" => &["current", "retainKeys"],
        "admit" => &[
            "available",
            "acknowledged",
            "priority",
            "examinedKeys",
            "maximumItems",
            "maximumBytes",
        ],
        "recover" => &[
            "requestedKeys",
            "returnedKeys",
            "pendingKeys",
            "attemptedKeys",
            "deferredKeys",
            "availableKeys",
            "unavailableAcknowledgedKeys",
            "acknowledged",
            "context",
            "expectedContext",
        ],
        _ => return Err(invalid()),
    };
    if value
        .keys()
        .any(|k| k != "entries" && !fields.contains(&k.as_str()))
        || serde_json::to_vec(value).map_err(|_| invalid())?.len() > LIMIT
    {
        return Err(invalid());
    }
    let rows = entries(value.get("entries"))?;
    let all = rows.iter().map(|r| key(r).to_owned()).collect::<Keys>();
    let mut payload = match action {
        "partition" => partition(value, &rows, &all)?,
        "recover" => recover(value, &rows, &all)?,
        "admit" => admission::select(value, &rows, &all)?,
        "merge" => {
            let mut current = entries(value.get("current"))?;
            let retain = keys(value.get("retainKeys"), None)?;
            if !retain.is_subset(&all) {
                return Err(invalid());
            }
            let known = current.iter().map(|r| key(r).to_owned()).collect::<Keys>();
            let retained = selected(&rows, |r| {
                retain.contains(key(r)) && !known.contains(key(r))
            });
            if current.len() + retained.len() > 10_000 {
                return Err(invalid());
            }
            let retained_keys: Vec<_> = retained.iter().map(key).collect();
            let retained_keys = json!(retained_keys);
            current.extend(retained);
            json!({"entries":current,"retainedKeys":retained_keys})
        }
        _ => return Err(invalid()),
    };
    if request.cancel.is_cancelled()
        || serde_json::to_vec(&payload).map_err(|_| invalid())?.len() > LIMIT
    {
        return Err(invalid());
    }
    let mut when = json!({"always":true});
    if let Some(steps) = postprocess {
        let processed = super::data::transform_select::postprocess(&payload, &steps, &|| {
            request.cancel.is_cancelled()
        });
        let object = payload.as_object_mut().ok_or_else(invalid)?;
        match processed {
            Ok(value) => {
                object.insert("processed".into(), value);
                object.insert("postprocess".into(), json!({"status":"ok"}));
                when["postprocessPassed"] = json!(true);
                when["postprocessFailed"] = json!(false);
            }
            Err(_) => {
                object.insert("postprocess".into(), json!({"status":"failed", "reason":"input-shape-or-limit", "retryProvider":false}));
                when["postprocessPassed"] = json!(false);
                when["postprocessFailed"] = json!(true);
            }
        }
    }
    Ok(NodeOutcome {
        output: json!({"when":when, "payload":payload}),
    })
}
