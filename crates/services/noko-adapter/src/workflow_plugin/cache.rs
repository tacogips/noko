//! Owner-bound SQLite cache built-ins for validated workflow invocations.
use super::composition::OwnerCacheStore;
use std::{collections::BTreeSet, time::Duration};

use noko_clock::Clock;
use noko_memory::cache::{
    CachePolicy, CacheProtection, CachePut, CacheReference, CacheResult, MAXIMUM_FRAME_BYTES,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Map, Value};

use super::BuiltinWorkflow;

const INPUT_LIMIT: usize = 1_000_000;

/// The host selects the owner store, workflow identity, scope grants and maintenance authority.
pub struct CacheBuiltinWorkflow<'a> {
    pub store: OwnerCacheStore,
    pub workflow_id: WorkflowId,
    pub allowed_scopes: BTreeSet<String>,
    pub maintenance_cache_ids: BTreeSet<String>,
    pub clock: &'a dyn Clock,
    pub fallback: &'a dyn BuiltinWorkflow,
}

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized cache operation".into())
}
fn is_cache(id: &str) -> bool {
    matches!(
        id,
        "noko/cache-configure"
            | "noko/cache-exchange"
            | "noko/cache-put"
            | "noko/cache-get"
            | "noko/cache-delete"
            | "noko/cache-prune"
            | "noko/cache-protect"
            | "noko/cache-reconcile"
            | "noko/cache-maintain"
    )
}
struct Budget(usize);
impl std::io::Write for Budget {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0 = self
            .0
            .checked_sub(bytes.len())
            .ok_or_else(|| std::io::Error::other("cache frame limit"))?;
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
fn bounded(value: &Value, limit: usize) -> Result<(), AdapterError> {
    serde_json::to_writer(Budget(limit), value).map_err(|_| invalid())
}
fn resolve<'a>(path: &str, input: &'a Value) -> Result<&'a Value, AdapterError> {
    if path.is_empty()
        || !path
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
    {
        return Err(invalid());
    }
    let mut parts = path.split('.');
    let first = parts.next().ok_or_else(invalid)?;
    let mut value = if first == "input" {
        input
    } else {
        input.get(first).ok_or_else(invalid)?
    };
    for part in parts {
        if part.is_empty() {
            return Err(invalid());
        }
        value = value.get(part).ok_or_else(invalid)?;
    }
    Ok(value)
}
fn render(
    value: &Value,
    input: &Value,
    budget: &mut Budget,
    depth: usize,
) -> Result<Value, AdapterError> {
    if depth > 64 {
        return Err(invalid());
    }
    let result = match value {
        Value::String(s) if s.contains("{{") || s.contains("}}") => {
            let trimmed = s.trim();
            if let Some(path) = trimmed
                .strip_prefix("{{")
                .and_then(|s| s.strip_suffix("}}"))
                && !path.contains("{{")
                && !path.contains("}}")
            {
                let found = resolve(path.trim(), input)?;
                serde_json::to_writer(&mut *budget, found).map_err(|_| invalid())?;
                return Ok(found.clone());
            }
            let mut rest = s.as_str();
            let mut output = String::new();
            while let Some(start) = rest.find("{{") {
                if rest[..start].contains("}}") {
                    return Err(invalid());
                }
                output.push_str(&rest[..start]);
                rest = &rest[start + 2..];
                let end = rest.find("}}").ok_or_else(invalid)?;
                let found = resolve(rest[..end].trim(), input)?;
                match found {
                    Value::Null => {}
                    Value::String(v) => output.push_str(v),
                    v => output.push_str(&v.to_string()),
                }
                if output.len() > INPUT_LIMIT {
                    return Err(invalid());
                }
                rest = &rest[end + 2..];
            }
            if rest.contains("}}") {
                return Err(invalid());
            }
            output.push_str(rest);
            Value::String(output)
        }
        Value::Array(items) => {
            return items
                .iter()
                .map(|v| render(v, input, budget, depth + 1))
                .collect::<Result<Vec<_>, _>>()
                .map(Value::Array);
        }
        Value::Object(items) => {
            let mut output = Map::new();
            for (key, value) in items {
                serde_json::to_writer(&mut *budget, key).map_err(|_| invalid())?;
                output.insert(key.clone(), render(value, input, budget, depth + 1)?);
            }
            return Ok(Value::Object(output));
        }
        _ => value.clone(),
    };
    serde_json::to_writer(&mut *budget, &result).map_err(|_| invalid())?;
    Ok(result)
}
fn required(value: Option<&Value>) -> Result<Value, AdapterError> {
    Ok(value.ok_or_else(invalid)?.clone())
}
fn cache_result(stats: noko_memory::cache::CacheStats) -> CacheResult {
    CacheResult {
        results: vec![],
        deleted_count: 0,
        stats,
    }
}
impl BuiltinWorkflow for CacheBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_cache(id) {
            return Box::pin(async { Err(invalid()) });
        }
        self.fallback.execute(id, request)
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_cache(id) {
            return Box::pin(async { Err(invalid()) });
        }
        self.fallback.execute_authored(id, request, authored)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if !is_cache(id) {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow_id);
        }
        Box::pin(async move {
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let input = request.input.as_object().ok_or_else(invalid)?;
            bounded(&request.input, INPUT_LIMIT)?;
            let empty = Map::new();
            let config = authored.config.unwrap_or(&empty);
            serde_json::to_writer(Budget(INPUT_LIMIT), config).map_err(|_| invalid())?;
            for m in [input, config] {
                if ["cacheRoot", "root", "owner", "storeId"]
                    .iter()
                    .any(|k| m.contains_key(*k))
                {
                    return Err(invalid());
                }
            }
            let config = render(
                &Value::Object(config.clone()),
                &request.input,
                &mut Budget(INPUT_LIMIT),
                0,
            )?;
            let config = config.as_object().ok_or_else(invalid)?;
            let field = |key: &str| config.get(key).or_else(|| input.get(key));
            let text = |key: &str| {
                field(key)
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
            };
            let integer = |key: &str, default: i64| -> Result<i64, AdapterError> {
                match field(key) {
                    None => Ok(default),
                    Some(v) => v.as_i64().ok_or_else(invalid),
                }
            };
            let now = self.clock.now().timestamp_millis();
            if id == "noko/cache-maintain" {
                let ids: Vec<String> =
                    serde_json::from_value(required(field("cacheIds"))?).map_err(|_| invalid())?;
                if ids
                    .iter()
                    .any(|id| !self.maintenance_cache_ids.contains(id))
                {
                    return Err(invalid());
                }
                let seconds = match field("maxDurationSeconds") {
                    None => 120.0,
                    Some(v) => v.as_f64().ok_or_else(invalid)?,
                };
                if !seconds.is_finite() || !(0.0..=3600.0).contains(&seconds) || seconds == 0.0 {
                    return Err(invalid());
                }
                let started = self.clock.now();
                let result = self
                    .store
                    .maintain_with_clock(&ids, now, Duration::from_secs_f64(seconds), || {
                        self.clock
                            .now()
                            .signed_duration_since(started)
                            .to_std()
                            .unwrap_or(Duration::ZERO)
                    })
                    .map_err(|_| invalid())?;
                if result.status == "failed" {
                    return Err(invalid());
                }
                let output = serde_json::to_value(result).map_err(|_| invalid())?;
                bounded(&output, MAXIMUM_FRAME_BYTES as usize)?;
                return Ok(NodeOutcome { output });
            }
            let cache_id = text("cacheId").unwrap_or("retrieval-cache");
            if cache_id.starts_with("x-gateway-") || cache_id.starts_with("x-plugin-") {
                return Err(invalid());
            }
            let scope = text("scope").unwrap_or(self.workflow_id.as_str());
            if (scope.starts_with("x-gateway-") || scope.starts_with("x-plugin-"))
                || (scope != self.workflow_id.as_str() && !self.allowed_scopes.contains(scope))
            {
                return Err(invalid());
            }
            if id == "noko/cache-exchange" {
                let expected = match field("expectedRevision").ok_or_else(invalid)? {
                    Value::Null => None,
                    Value::String(value) => Some(value.as_str()),
                    _ => return Err(invalid()),
                };
                let entry = CachePut {
                    key: text("key").ok_or_else(invalid)?.to_owned(),
                    fetched_at: text("fetchedAt").ok_or_else(invalid)?.to_owned(),
                    payload: required(field("payload"))?,
                    protect_from_eviction: false,
                };
                let output = self
                    .store
                    .exchange(
                        cache_id,
                        scope,
                        &entry,
                        expected,
                        now,
                        integer("maxOutputBytes", MAXIMUM_FRAME_BYTES)?,
                    )
                    .map_err(|_| invalid())?;
                return Ok(NodeOutcome { output });
            }
            let result = match id {
                "noko/cache-configure" => cache_result(
                    self.store
                        .configure(
                            cache_id,
                            CachePolicy {
                                ttl_seconds: integer("ttlSeconds", 86_400)?,
                                max_bytes: integer("maxBytes", 268_435_456)?,
                            },
                            now,
                        )
                        .map_err(|_| invalid())?,
                ),
                "noko/cache-prune" => {
                    cache_result(self.store.prune(cache_id, now).map_err(|_| invalid())?)
                }
                "noko/cache-put" => {
                    let entries: Vec<CachePut> = if field("entries").is_some() {
                        serde_json::from_value(required(field("entries"))?)
                            .map_err(|_| invalid())?
                    } else {
                        vec![CachePut {
                            key: text("key").ok_or_else(invalid)?.to_owned(),
                            fetched_at: text("fetchedAt").ok_or_else(invalid)?.to_owned(),
                            payload: field("payload").ok_or_else(invalid)?.clone(),
                            protect_from_eviction: false,
                        }]
                    };
                    self.store
                        .put_with_options(
                            cache_id,
                            scope,
                            &entries,
                            now,
                            field("retainedReferences"),
                            false,
                        )
                        .map_err(|_| invalid())?
                }
                "noko/cache-get" => {
                    let keys: Vec<String> = if field("keys").is_some() {
                        serde_json::from_value(required(field("keys"))?).map_err(|_| invalid())?
                    } else {
                        vec![text("key").ok_or_else(invalid)?.to_owned()]
                    };
                    self.store
                        .get(
                            cache_id,
                            scope,
                            &keys,
                            now,
                            integer("maxOutputBytes", MAXIMUM_FRAME_BYTES)?,
                            true,
                        )
                        .map_err(|_| invalid())?
                }
                "noko/cache-delete" => {
                    let entries: Vec<CacheReference> = if field("entries").is_some() {
                        serde_json::from_value(required(field("entries"))?)
                            .map_err(|_| invalid())?
                    } else {
                        vec![CacheReference {
                            key: text("key").ok_or_else(invalid)?.to_owned(),
                            revision: text("expectedRevision").ok_or_else(invalid)?.to_owned(),
                        }]
                    };
                    self.store
                        .delete(cache_id, scope, &entries, now)
                        .map_err(|_| invalid())?
                }
                "noko/cache-protect" => {
                    let entries: Vec<CacheProtection> =
                        serde_json::from_value(required(field("entries"))?)
                            .map_err(|_| invalid())?;
                    self.store
                        .protect(cache_id, scope, &entries, now)
                        .map_err(|_| invalid())?
                }
                "noko/cache-reconcile" => self
                    .store
                    .reconcile(
                        cache_id,
                        scope,
                        field("references").ok_or_else(invalid)?,
                        now,
                    )
                    .map_err(|_| invalid())?,
                _ => return Err(invalid()),
            };
            let output = serde_json::to_value(result).map_err(|_| invalid())?;
            bounded(&output, MAXIMUM_FRAME_BYTES as usize)?;
            Ok(NodeOutcome { output })
        })
    }
}
