use super::{Budget, allowed, canonical, invalid, transform_select, validate_payload};
use noko_session::AdapterError;
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};

type Result<T> = std::result::Result<T, AdapterError>;

pub(super) fn seal(batches: &[Value], key: &str, context: &Value) -> Result<Value> {
    let digests = batches
        .iter()
        .map(canonical::digest)
        .collect::<Result<Vec<_>>>()?;
    Ok(json!({"version":1,"identityKey":key,"context":context,"batchDigests":digests}))
}

pub(super) fn gather(
    config: &Map<String, Value>,
    join: &Value,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value> {
    if !allowed(
        config,
        &[
            "join",
            "groupId",
            "selectedIdsFrom",
            "jsonSchema",
            "allowPartial",
        ],
    ) {
        return Err(invalid());
    }
    let partial = match config.get("allowPartial") {
        None => false,
        Some(Value::Bool(v)) => *v,
        _ => return Err(invalid()),
    };
    let group = config
        .get("groupId")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= 1024)
        .ok_or_else(invalid)?;
    let j = join.as_object().ok_or_else(invalid)?;
    super::check_depth(join, 0)?;
    serde_json::to_writer(&mut Budget(16_000_000), join).map_err(|_| invalid())?;
    if j.get("groupId").and_then(Value::as_str) != Some(group) {
        return Err(invalid());
    }
    let complete = j
        .get("allBranchesCompleted")
        .and_then(Value::as_bool)
        .ok_or_else(invalid)?;
    if !partial && !complete {
        return Err(invalid());
    }
    let branches = j
        .get("branches")
        .and_then(Value::as_array)
        .filter(|a| a.len() <= 10_000)
        .ok_or_else(invalid)?;
    let receipt = j
        .get("context")
        .and_then(Value::as_object)
        .filter(|r| {
            r.len() == 4
                && ["version", "identityKey", "context", "batchDigests"]
                    .iter()
                    .all(|k| r.contains_key(*k))
        })
        .ok_or_else(invalid)?;
    if receipt.get("version") != Some(&json!(1)) {
        return Err(invalid());
    }
    let key = receipt
        .get("identityKey")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= 256)
        .ok_or_else(invalid)?;
    let digests = receipt
        .get("batchDigests")
        .and_then(Value::as_array)
        .filter(|d| d.len() == branches.len())
        .ok_or_else(invalid)?;
    let selection = config
        .get("selectedIdsFrom")
        .map(|v| {
            let s = v
                .as_str()
                .filter(|s| s.starts_with('/') && s.len() <= 1024)
                .ok_or_else(invalid)?;
            transform_select::pointer(&Value::String(s.to_owned()))
        })
        .transpose()?;
    let mut ordered = HashMap::new();
    let mut failures = 0;
    for branch in branches {
        let b = branch.as_object().ok_or_else(invalid)?;
        let state = b
            .get("status")
            .and_then(Value::as_str)
            .ok_or_else(invalid)?;
        if state != "completed" && (state != "failed" || !partial) {
            return Err(invalid());
        }
        if state == "failed" {
            failures += 1;
        }
        let index = b
            .get("index")
            .and_then(Value::as_u64)
            .and_then(|n| usize::try_from(n).ok())
            .filter(|i| *i < digests.len())
            .ok_or_else(invalid)?;
        if ordered.insert(index, b).is_some() {
            return Err(invalid());
        }
    }
    if complete != (failures == 0) {
        return Err(invalid());
    }
    let mut items_out = Vec::new();
    let mut failed = Vec::new();
    let mut identities = HashSet::new();
    let mut total = 0;
    for (index, digest) in digests.iter().enumerate() {
        if cancelled() {
            return Err(AdapterError("plugin invocation cancelled".into()));
        }
        let b = ordered.get(&index).ok_or_else(invalid)?;
        let items = b
            .get("item")
            .and_then(Value::as_array)
            .filter(|a| !a.is_empty() && a.len() <= 10_000)
            .ok_or_else(invalid)?;
        if digest.as_str() != Some(canonical::digest(&Value::Array(items.clone()))?.as_str()) {
            return Err(invalid());
        }
        let mut batch_ids = HashSet::new();
        for item in items {
            let id = item
                .as_object()
                .and_then(|o| o.get(key))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or_else(invalid)?;
            if !batch_ids.insert(id) || !identities.insert(id.to_owned()) {
                return Err(invalid());
            }
        }
        total += items.len();
        if total > 10_000 {
            return Err(invalid());
        }
        if b.get("status").and_then(Value::as_str) == Some("failed") {
            failed.extend(items.iter().map(|v| v[key].clone()));
            continue;
        }
        let selected = if let Some(path) = &selection {
            let values = b
                .get("output")
                .and_then(|v| transform_select::lookup(v, path))
                .and_then(Value::as_array)
                .filter(|a| a.len() <= 10_000)
                .ok_or_else(invalid)?;
            let mut selected = HashSet::new();
            for value in values {
                let id = value
                    .as_str()
                    .filter(|id| batch_ids.contains(id))
                    .ok_or_else(invalid)?;
                selected.insert(id);
            }
            selected
        } else {
            batch_ids
        };
        items_out.extend(
            items
                .iter()
                .filter(|v| v[key].as_str().is_some_and(|id| selected.contains(id)))
                .cloned(),
        );
    }
    let count = items_out.len();
    let mut output = json!({"items":items_out,"itemCount":total,"selectedCount":count,"context":receipt["context"]});
    if partial {
        output["failedItemIds"] = json!(failed);
        output["failedBatchCount"] = json!(failures);
    }
    validate_payload(config, &output)?;
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::workflow_plugin::data::batch;

    #[test]
    fn bound_batch_round_trip_and_tampering() {
        let batch_config = json!({"items":[{"id":"a"},{"id":"b"}],"size":1,"uniqueBy":"id","bindItems":true,"context":{"origin":"fixture"}});
        let result = batch(batch_config.as_object().unwrap()).unwrap();
        let mut join = json!({"groupId":"g","allBranchesCompleted":true,"context":result["receipt"],"branches":[{"index":1,"status":"completed","item":result["items"][1],"output":{"selected":["b"]}},{"index":0,"status":"completed","item":result["items"][0],"output":{"selected":[]}}]});
        let config = json!({"groupId":"g","selectedIdsFrom":"/selected"});
        let output = gather(config.as_object().unwrap(), &join, &|| false).unwrap();
        assert_eq!(
            output,
            json!({"items":[{"id":"b"}],"itemCount":2,"selectedCount":1,"context":{"origin":"fixture"}})
        );
        join["branches"][0]["item"][0]["id"] = json!("forged");
        assert!(gather(config.as_object().unwrap(), &join, &|| false).is_err());
    }

    #[test]
    fn partial_and_join_guards() {
        let items = vec![json!([{"id":"a"}]), json!([{"id":"b"}])];
        let receipt = seal(&items, "id", &Value::Null).unwrap();
        let mut join = json!({"groupId":"g","allBranchesCompleted":false,"context":receipt,"branches":[{"index":0,"status":"completed","item":items[0]},{"index":1,"status":"failed","item":items[1]}]});
        let config = json!({"groupId":"g","allowPartial":true});
        let output = gather(config.as_object().unwrap(), &join, &|| false).unwrap();
        assert_eq!(output["failedItemIds"], json!(["b"]));
        assert_eq!(output["failedBatchCount"], 1);
        join["allBranchesCompleted"] = json!(true);
        assert!(gather(config.as_object().unwrap(), &join, &|| false).is_err());
    }
    #[test]
    fn rejects_invalid_provenance_and_oversize() {
        let items = vec![json!([{"id":"a"}]), json!([{"id":"b"}])];
        let receipt = seal(&items, "id", &Value::Null).unwrap();
        assert_eq!(
            receipt["batchDigests"][0],
            "3f2d3382920cf76f6c108c87a501b0c6742601774c5db8bd3d71732299a9d852"
        );
        let join = json!({"groupId":"g","allBranchesCompleted":true,"context":receipt,"branches":[{"index":0,"status":"completed","item":items[0],"output":{"selected":["a"]}},{"index":1,"status":"completed","item":items[1],"output":{"selected":["b"]}}]});
        let config = json!({"groupId":"g","selectedIdsFrom":"/selected"});
        let check = |join: &Value| gather(config.as_object().unwrap(), join, &|| false).is_err();
        let mut bad = join.clone();
        bad["branches"][1]["index"] = json!(0);
        assert!(check(&bad));
        bad["branches"][1]["index"] = json!(2);
        assert!(check(&bad));
        bad = join.clone();
        bad["branches"][0]["output"]["selected"] = json!(["b"]);
        assert!(check(&bad));
        bad = join.clone();
        bad["branches"][1]["item"] = items[0].clone();
        bad["context"]["batchDigests"][1] = bad["context"]["batchDigests"][0].clone();
        assert!(check(&bad));
        bad = join;
        bad["padding"] = json!("x".repeat(16_000_001));
        assert!(check(&bad));
    }
}
