//! Workflow-scoped, revisioned per-page JSON object state.
use std::collections::BTreeSet;

use noko_memory::kvstore::KvStore;
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use super::data::render_config;

pub(super) const KEY_PREFIX: &str = "noko/page-state/";
const MAX_STATE_BYTES: usize = 65_536;
const MAX_RECORD_BYTES: usize = MAX_STATE_BYTES + 4096;
const MAX_PAGE_ID_BYTES: usize = 400;

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized page state operation".into())
}
fn conflict() -> AdapterError {
    AdapterError("page state revision conflict; reload before continuing".into())
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Record {
    format: u8,
    page_id: String,
    revision: i64,
    state: Map<String, Value>,
}

pub(super) fn execute(
    store: &KvStore,
    workflow: &str,
    allowed: &BTreeSet<String>,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
        return Err(invalid());
    }
    let config = render_config(
        "noko/page-state",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if config.keys().any(|key| {
        !["action", "pageId", "scope", "expectedRevision", "state"].contains(&key.as_str())
    }) {
        return Err(invalid());
    }
    let text = |name: &str| {
        config
            .get(name)
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(invalid)
    };
    let action = text("action")?;
    let page_id = text("pageId")?;
    if page_id.len() > MAX_PAGE_ID_BYTES {
        return Err(invalid());
    }
    let scope = match config.get("scope") {
        None => workflow,
        Some(_) => text("scope")?,
    };
    if scope != workflow && !allowed.contains(scope) {
        return Err(invalid());
    }
    // Hex makes the namespace injective even when page identities contain separators.
    let key = format!(
        "{KEY_PREFIX}{}",
        page_id
            .as_bytes()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>()
    );
    let previous = store
        .get_entry_bounded(scope, &key, MAX_RECORD_BYTES)
        .map_err(|_| invalid())?
        .map(|r| r.value);
    let mut record: Record = previous
        .clone()
        .map(serde_json::from_value)
        .transpose()
        .map_err(|_| invalid())?
        .unwrap_or_else(|| Record {
            format: 1,
            page_id: page_id.to_owned(),
            revision: 0,
            state: Map::new(),
        });
    if record.format != 1
        || record.page_id != page_id
        || record.revision < 0
        || serde_json::to_vec(&record.state)
            .map_err(|_| invalid())?
            .len()
            > MAX_STATE_BYTES
    {
        return Err(invalid());
    }
    match action {
        "load" if !config.contains_key("state") && !config.contains_key("expectedRevision") => {}
        "update" => {
            let revision = config
                .get("expectedRevision")
                .and_then(Value::as_i64)
                .filter(|v| *v >= 0)
                .ok_or_else(invalid)?;
            let state = config
                .get("state")
                .and_then(Value::as_object)
                .ok_or_else(invalid)?;
            if serde_json::to_vec(state).map_err(|_| invalid())?.len() > MAX_STATE_BYTES {
                return Err(invalid());
            }
            if revision != record.revision {
                return Err(conflict());
            }
            record.revision = record.revision.checked_add(1).ok_or_else(invalid)?;
            record.state = state.clone();
            let value = serde_json::to_value(&record).map_err(|_| invalid())?;
            if request.cancel.is_cancelled() {
                return Err(invalid());
            }
            if !store
                .compare_exchange_bounded(
                    scope,
                    &key,
                    previous.as_ref(),
                    Some(&value),
                    MAX_RECORD_BYTES,
                )
                .map_err(|_| invalid())?
            {
                return Err(conflict());
            }
        }
        _ => return Err(invalid()),
    }
    Ok(NodeOutcome {
        output: json!({"when":{"always":true},"payload":{"pageId":record.page_id,"revision":record.revision,"state":record.state}}),
    })
}
