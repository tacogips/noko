//! CLI access to the owner-scoped cache store.
use super::Command;
use crate::composition::Composition;
use noko_memory::cache::{
    CacheError, CachePolicy, CacheProtection, CachePut, CacheReference, CacheResult, CacheStore,
};
use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;
use std::{io::Read, path::PathBuf, time::Duration};

fn required<'a>(cmd: &'a Command, key: &str) -> Result<&'a str, String> {
    cmd.value(key).ok_or_else(|| format!("--{key} is required"))
}
fn number<T: std::str::FromStr>(cmd: &Command, key: &str, default: T) -> Result<T, String> {
    cmd.value(key).map_or(Ok(default), |v| {
        v.parse().map_err(|_| format!("invalid --{key}"))
    })
}
fn read<T: DeserializeOwned>(path: &str) -> Result<T, String> {
    let mut text = String::new();
    if path == "-" {
        std::io::stdin()
            .read_to_string(&mut text)
            .map_err(super::runtime_error)?;
    } else {
        text = std::fs::read_to_string(path).map_err(super::runtime_error)?;
    }
    serde_json::from_str(&text).map_err(|e| e.to_string())
}
fn emit(value: &impl Serialize) -> Result<(), String> {
    println!(
        "{}",
        serde_json::to_string(value).map_err(super::runtime_error)?
    );
    Ok(())
}
fn sort_result_payloads(result: &mut CacheResult) {
    for lookup in &mut result.results {
        if let Some(payload) = lookup
            .entry
            .as_mut()
            .and_then(|entry| entry.payload.as_mut())
        {
            payload.sort_all_objects();
        }
    }
}
fn references(cmd: &Command) -> Result<Vec<CacheReference>, String> {
    if let Some(path) = cmd.value("entries-file") {
        return read(path);
    }
    Ok(vec![CacheReference {
        key: required(cmd, "key")?.into(),
        revision: required(cmd, "expected-revision")?.into(),
    }])
}
fn cache_error(error: CacheError) -> String {
    if matches!(error, CacheError::Invalid(_)) {
        error.to_string()
    } else {
        super::runtime_error(error)
    }
}
pub(super) fn run(cmd: &Command, ctx: &Composition) -> Result<(), String> {
    if cmd
        .value("output")
        .is_some_and(|v| !matches!(v, "text" | "json"))
    {
        return Err("output must be text or json".into());
    }
    let unsupported: &[&str] = match cmd.operation.as_str() {
        "keys" => &[
            "entries-file",
            "references-file",
            "key",
            "expected-revision",
        ],
        "protect" | "delete" => &["references-file"],
        "reconcile" => &["entries-file", "key", "expected-revision"],
        "prune" => &[
            "scope",
            "entries-file",
            "references-file",
            "key",
            "expected-revision",
        ],
        _ => &[],
    };
    for key in unsupported {
        if cmd.value(key).is_some() {
            return Err(format!(
                "--{key} is not supported by cache {}",
                cmd.operation
            ));
        }
    }
    if cmd.value("entries-file").is_some()
        && ["key", "expected-revision", "fetched-at", "payload-file"]
            .iter()
            .any(|key| cmd.value(key).is_some())
    {
        return Err("--entries-file cannot be combined with individual entry options".into());
    }
    if cmd.value("keys-file").is_some() && cmd.value("key").is_some() {
        return Err("--keys-file and --key are mutually exclusive".into());
    }
    let root = cmd
        .value("cache-root")
        .map_or_else(|| ctx.app_root.join("cache"), PathBuf::from);
    let store = CacheStore::new(root);
    let now = chrono::Utc::now().timestamp_millis();
    if cmd.operation == "maintain" {
        if !cmd.positional.is_empty() {
            return Err("maintain takes no cache ID".into());
        }
        let ids: Vec<String> = read(required(cmd, "cache-ids-file")?)?;
        return emit(
            &store
                .maintain(
                    &ids,
                    now,
                    Duration::from_secs(number(cmd, "max-duration-seconds", 120)?),
                )
                .map_err(cache_error)?,
        );
    }
    if cmd.positional.len() != 1 {
        return Err("expected one cache ID".into());
    }
    let id = &cmd.positional[0];
    let scope = || required(cmd, "scope");
    match cmd.operation.as_str() {
        "configure" => {
            let policy = CachePolicy {
                ttl_seconds: number(cmd, "ttl-seconds", 86_400)?,
                max_bytes: number(cmd, "max-bytes", 268_435_456)?,
            };
            let stats = store.configure(id, policy, now).map_err(cache_error)?;
            let mut value = serde_json::json!({"deletedCount": 0, "results": [], "stats": stats});
            value.sort_all_objects();
            emit(&value)
        }
        "put" => {
            if cmd.value("request-file").is_some() {
                return Err("--request-file is not supported by the cache store".into());
            }
            let entries: Vec<CachePut> = if let Some(path) = cmd.value("entries-file") {
                read(path)?
            } else {
                vec![CachePut {
                    key: required(cmd, "key")?.into(),
                    fetched_at: required(cmd, "fetched-at")?.into(),
                    payload: read(required(cmd, "payload-file")?)?,
                    protect_from_eviction: false,
                }]
            };
            let refs: Option<Value> = cmd.value("references-file").map(read).transpose()?;
            emit(
                &store
                    .put_with_options(id, scope()?, &entries, now, refs.as_ref(), false)
                    .map_err(cache_error)?,
            )
        }
        "keys" => emit(&store.keys(id, scope()?, 1000).map_err(cache_error)?),
        "get" => {
            let keys: Vec<String> = if let Some(path) = cmd.value("keys-file") {
                read(path)?
            } else if cmd.operation == "keys" && cmd.value("entries-file").is_some() {
                let refs = references(cmd)?;
                refs.into_iter().map(|r| r.key).collect()
            } else {
                vec![required(cmd, "key")?.into()]
            };
            let mut result = store
                .get(
                    id,
                    scope()?,
                    &keys,
                    now,
                    number(cmd, "max-output-bytes", 67_108_864)?,
                    cmd.operation == "get",
                )
                .map_err(cache_error)?;
            sort_result_payloads(&mut result);
            emit(&result)
        }
        "delete" => emit(
            &store
                .delete(id, scope()?, &references(cmd)?, now)
                .map_err(cache_error)?,
        ),
        "protect" => {
            let entries: Vec<CacheProtection> = if let Some(path) = cmd.value("entries-file") {
                read(path)?
            } else {
                vec![CacheProtection {
                    key: required(cmd, "key")?.into(),
                    revision: required(cmd, "expected-revision")?.into(),
                    protect_from_eviction: true,
                }]
            };
            emit(
                &store
                    .protect(id, scope()?, &entries, now)
                    .map_err(cache_error)?,
            )
        }
        "reconcile" => {
            let snapshot: Value = read(required(cmd, "references-file")?)?;
            emit(
                &store
                    .reconcile(id, scope()?, &snapshot, now)
                    .map_err(cache_error)?,
            )
        }
        "prune" => {
            let stats = store.prune(id, now).map_err(cache_error)?;
            let mut value = serde_json::json!({"deletedCount": 0, "results": [], "stats": stats});
            value.sort_all_objects();
            emit(&value)
        }
        _ => Err("unknown cache operation".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_get_sorts_payload_without_reordering_typed_fields() {
        let mut result: CacheResult = serde_json::from_str(
            r#"{
            "results":[{"key":"k","status":"hit","entry":{"key":"k","scope":"s",
              "revision":"r","fetchedAt":"t","expiresAt":"t",
              "payload":{"z":0,"a":{"z":1,"a":2}},"byteCount":1,"protectFromEviction":false}}],
            "deletedCount":0,"stats":{"entryCount":1,"byteCount":1,"expiredCount":0,
              "evictedCount":0,"protectedByteCount":0,"policy":{"ttlSeconds":1,"maxBytes":1}}
        }"#,
        )
        .unwrap();
        sort_result_payloads(&mut result);
        let encoded = serde_json::to_string(&result).unwrap();
        assert!(
            encoded.starts_with(
                r#"{"results":[{"key":"k","status":"hit","entry":{"key":"k","scope":"s"#
            )
        );
        assert!(encoded.contains(r#""payload":{"a":{"a":2,"z":1},"z":0}"#));
    }
}
