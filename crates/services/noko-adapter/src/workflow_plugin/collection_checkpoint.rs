//! Host-bound collection acquisition and processing checkpoints.
use std::collections::HashSet;

use noko_memory::kvstore::KvStore;
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::data::render_config;

const MAX_BYTES: usize = 8_000_000 - 128;
const LIMIT: usize = 10_000;

fn invalid() -> AdapterError {
    AdapterError("invalid collection checkpoint configuration or metadata".into())
}
fn conflict() -> AdapterError {
    AdapterError("collection checkpoint revision conflict; reload before continuing".into())
}
#[derive(Clone, Deserialize, Serialize, Hash, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Item {
    id: String,
    version: String,
}
impl Item {
    fn validate(&self) -> Result<(), AdapterError> {
        if [&self.id, &self.version]
            .iter()
            .any(|s| s.trim().is_empty() || s.len() > 1024)
        {
            return Err(invalid());
        }
        Ok(())
    }
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct State {
    format: u32,
    revision: i64,
    cursor: Value,
    acquisition_complete: bool,
    pending: Vec<Item>,
    acknowledged: Vec<Item>,
}
impl Default for State {
    fn default() -> Self {
        Self {
            format: 1,
            revision: 0,
            cursor: Value::Null,
            acquisition_complete: false,
            pending: vec![],
            acknowledged: vec![],
        }
    }
}
fn size<T: Serialize>(value: &T) -> Result<usize, AdapterError> {
    serde_json::to_vec(value)
        .map(|v| v.len())
        .map_err(|_| invalid())
}
fn cursor_valid(cursor: &Value) -> Result<(), AdapterError> {
    if cursor.as_str().is_some_and(|s| s.trim().is_empty()) || size(cursor)? > 16_384 {
        return Err(invalid());
    }
    Ok(())
}
impl State {
    fn validate(&self) -> Result<(), AdapterError> {
        let pending: HashSet<_> = self.pending.iter().collect();
        let acknowledged: HashSet<_> = self.acknowledged.iter().collect();
        if self.format != 1
            || self.revision < 0
            || self.pending.len() > LIMIT
            || self.acknowledged.len() > LIMIT
            || pending.len() != self.pending.len()
            || acknowledged.len() != self.acknowledged.len()
            || !pending.is_disjoint(&acknowledged)
            || size(self)? > MAX_BYTES
        {
            return Err(invalid());
        }
        cursor_valid(&self.cursor)?;
        for item in self.pending.iter().chain(&self.acknowledged) {
            item.validate()?;
        }
        Ok(())
    }
    fn trim(&mut self) -> Result<(), AdapterError> {
        if self.acknowledged.len() > LIMIT {
            self.acknowledged.drain(..self.acknowledged.len() - LIMIT);
        }
        let all = std::mem::take(&mut self.acknowledged);
        let base = size(self)?;
        if base > MAX_BYTES {
            return Err(invalid());
        }
        let sizes = all.iter().map(size).collect::<Result<Vec<_>, _>>()?;
        let mut total = base + sizes.iter().sum::<usize>() + sizes.len().saturating_sub(1);
        let mut drop_count = 0;
        while total > MAX_BYTES && drop_count < sizes.len() {
            total -= sizes[drop_count] + usize::from(sizes.len() - drop_count > 1);
            drop_count += 1;
        }
        self.acknowledged = all.into_iter().skip(drop_count).collect();
        Ok(())
    }
}

pub(super) fn execute(
    store: &KvStore,
    workflow: &str,
    allowed: &std::collections::BTreeSet<String>,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
        return Err(invalid());
    }
    let config = render_config(
        "noko/collection-checkpoint",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if config.keys().any(|k| {
        ![
            "action",
            "key",
            "scope",
            "expectedRevision",
            "items",
            "cursor",
            "acquisitionComplete",
        ]
        .contains(&k.as_str())
    }) {
        return Err(invalid());
    }
    let text = |key: &str| {
        config
            .get(key)
            .and_then(Value::as_str)
            .filter(|v| !v.trim().is_empty())
            .ok_or_else(invalid)
    };
    let action = text("action")?;
    let key = text("key")?;
    if key.starts_with(super::page_state::KEY_PREFIX) {
        return Err(invalid());
    }
    let scope = match config.get("scope") {
        None => workflow,
        Some(_) => text("scope")?,
    };
    if scope != workflow && !allowed.contains(scope) {
        return Err(invalid());
    }
    let previous = store
        .get_entry_bounded(scope, key, MAX_BYTES + 4096)
        .map_err(|_| invalid())?
        .map(|r| r.value);
    let mut state: State = previous
        .clone()
        .map(serde_json::from_value)
        .transpose()
        .map_err(|_| invalid())?
        .unwrap_or_default();
    state.validate()?;
    if action == "load" {
        if ["expectedRevision", "items", "cursor", "acquisitionComplete"]
            .iter()
            .any(|k| config.contains_key(*k))
        {
            return Err(invalid());
        }
    } else {
        if action != "record" && action != "acknowledge" {
            return Err(invalid());
        }
        let revision = config
            .get("expectedRevision")
            .and_then(Value::as_i64)
            .filter(|v| *v >= 0)
            .ok_or_else(invalid)?;
        let raw = config
            .get("items")
            .and_then(Value::as_array)
            .filter(|v| v.len() <= LIMIT)
            .ok_or_else(invalid)?;
        if revision != state.revision {
            return Err(conflict());
        }
        let items: Vec<Item> = raw
            .iter()
            .cloned()
            .map(serde_json::from_value)
            .collect::<Result<_, _>>()
            .map_err(|_| invalid())?;
        for item in &items {
            item.validate()?;
        }
        if items.iter().collect::<HashSet<_>>().len() != items.len() {
            return Err(invalid());
        }
        let known: HashSet<_> = state
            .pending
            .iter()
            .chain(&state.acknowledged)
            .cloned()
            .collect();
        if action == "record" {
            let cursor = config.get("cursor").ok_or_else(invalid)?;
            cursor_valid(cursor)?;
            let complete = match config.get("acquisitionComplete") {
                None => cursor.is_null(),
                Some(Value::Bool(v)) => *v,
                _ => return Err(invalid()),
            };
            state
                .pending
                .extend(items.into_iter().filter(|i| !known.contains(i)));
            state.cursor = cursor.clone();
            state.acquisition_complete = complete;
        } else {
            if config.contains_key("cursor")
                || config.contains_key("acquisitionComplete")
                || items.iter().any(|i| !known.contains(i))
            {
                return Err(invalid());
            }
            let completed: HashSet<_> = items.iter().collect();
            state.pending.retain(|i| !completed.contains(i));
            let prior: HashSet<_> = state.acknowledged.iter().cloned().collect();
            state
                .acknowledged
                .extend(items.into_iter().filter(|i| !prior.contains(i)));
        }
        state.revision = state.revision.checked_add(1).ok_or_else(invalid)?;
        state.trim()?;
        state.validate()?;
        let value = serde_json::to_value(&state).map_err(|_| invalid())?;
        if request.cancel.is_cancelled() {
            return Err(invalid());
        }
        if !store
            .compare_exchange_bounded(scope, key, previous.as_ref(), Some(&value), MAX_BYTES)
            .map_err(|_| invalid())?
        {
            return Err(conflict());
        }
    }
    let mut payload = serde_json::to_value(&state).map_err(|_| invalid())?;
    payload["pendingCount"] = json!(state.pending.len());
    payload["processingComplete"] = json!(state.pending.is_empty());
    Ok(NodeOutcome {
        output: json!({"when":{"always":true,"acquire":!state.acquisition_complete,"process":!state.pending.is_empty()},"payload":payload}),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;
    use tokio_util::sync::CancellationToken;

    #[test]
    fn record_acknowledge_replay_and_reopen() {
        let root = std::env::temp_dir().join(format!("noko-checkpoint-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        let root = root.canonicalize().unwrap();
        let store = KvStore::new(&root, "state").unwrap();
        let request = PluginExecutionRequest {
            operation_id: "op".into(),
            input: json!({"cursor": {}}),
            attachments: vec![],
            cancel: CancellationToken::new(),
        };
        let invoke = |store: &KvStore, config: Value| {
            let config = config.as_object().unwrap();
            execute(
                store,
                "flow",
                &BTreeSet::new(),
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: Some(config),
                },
            )
            .map(|o| o.output)
        };
        let item = json!({"id":"a", "version":"v1"});
        let initial = invoke(&store, json!({"action":"load", "key":"k"})).unwrap();
        assert_eq!(
            initial["when"],
            json!({"always":true,"acquire":true,"process":false})
        );
        let recorded = invoke(&store, json!({"action":"record","key":"k","expectedRevision":0,"items":[item],"cursor":"{{ input.cursor }}"})).unwrap();
        assert_eq!(recorded["payload"]["cursor"], json!({}));
        assert_eq!(recorded["when"]["process"], true);
        assert!(
            invoke(
                &store,
                json!({"action":"record","key":"k","expectedRevision":0,"items":[],"cursor":null})
            )
            .is_err()
        );
        let ack = invoke(
            &store,
            json!({"action":"acknowledge","key":"k","expectedRevision":1,"items":[item]}),
        )
        .unwrap();
        assert_eq!(ack["payload"]["processingComplete"], true);
        let reopened = KvStore::new(&root, "state").unwrap();
        let replay = invoke(
            &reopened,
            json!({"action":"record","key":"k","expectedRevision":2,"items":[item],"cursor":null}),
        )
        .unwrap();
        assert_eq!(replay["payload"]["pendingCount"], 0);
        assert_eq!(replay["when"]["acquire"], false);
        assert!(invoke(&reopened, json!({"action":"acknowledge","key":"k","expectedRevision":3,"items":[{"id":"x","version":"1"}]})).is_err());
        assert!(
            invoke(
                &reopened,
                json!({"action":"load","key":"k","scope":"other"})
            )
            .is_err()
        );
        assert!(
            invoke(
                &reopened,
                json!({"action":"load","key":"k","kvRoot":"elsewhere"})
            )
            .is_err()
        );
    }
}
