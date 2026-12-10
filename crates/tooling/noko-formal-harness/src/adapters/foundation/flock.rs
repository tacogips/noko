use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_flock::{
    LockKey, LockMode,
    model::{AcquireAction, RegistryModel, ReleaseAction},
};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
macro_rules! helper {
    ($name:literal,$cover:literal) => {
        AdapterEntry {
            module: "Foundation.Flock",
            function: $name,
            kind: AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $cover }),
        }
    };
}
macro_rules! relation { ($name:literal,$call:ident) => { AdapterEntry { module:"Foundation.Flock", function:$name, kind:AdapterKind::Relational { call:$call, relation:registry_relation, why:"Replay valid path-keyed registries; compare holder maps and ignore the model-only osLocked field" } } }; }
pub const ENTRIES: &[AdapterEntry] = &[
    helper!("totalDepth", "release"),
    relation!("acquire", acquire),
    relation!("release", release),
    AdapterEntry {
        module: "Foundation.Flock",
        function: "registryReleaseActions",
        kind: AdapterKind::Direct { call: actions },
    },
    helper!("tokens", "registryReleaseActions"),
    helper!("findHolder", "release"),
    helper!("bumpHolder", "acquire"),
    helper!("dropHolder", "release"),
    helper!("tokenReleaseActions", "registryReleaseActions"),
    helper!("holderReleaseActions", "registryReleaseActions"),
];
fn err(s: &str) -> AdapterError {
    AdapterError::Decode(s.into())
}
fn s<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v.get(k).and_then(Value::as_str).ok_or_else(|| err(k))
}
fn id(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|_| err("holder"))
}
fn mode(v: &str) -> Result<LockMode, AdapterError> {
    match v {
        "shared" => Ok(LockMode::Shared),
        "exclusive" => Ok(LockMode::Exclusive),
        _ => Err(err("mode")),
    }
}
struct Replay {
    model: RegistryModel,
    modes: BTreeMap<String, LockMode>,
    holders: BTreeSet<u64>,
}
fn replay(v: &Value) -> Result<Replay, AdapterError> {
    let mut r = Replay {
        model: RegistryModel::default(),
        modes: BTreeMap::new(),
        holders: BTreeSet::new(),
    };
    for pair in v.as_array().ok_or_else(|| err("reg"))? {
        let p = pair
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| err("pair"))?;
        let key = p[0].as_str().ok_or_else(|| err("key"))?;
        if key.is_empty() || !key.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Err(AdapterError::Domain("simple path key".into()));
        }
        let entry = &p[1];
        let m = mode(s(entry, "mode")?)?;
        if r.modes.insert(key.into(), m).is_some() {
            return Err(err("duplicate key"));
        }
        let hs = entry
            .get("holders")
            .and_then(Value::as_array)
            .ok_or_else(|| err("holders"))?;
        if hs.is_empty() || (m == LockMode::Exclusive && hs.len() != 1) {
            return Err(err("invalid holders"));
        }
        let mut seen = BTreeSet::new();
        for h in hs {
            let n = id(h.get("holder").ok_or_else(|| err("holder"))?)?;
            let depth = id(h.get("depth").ok_or_else(|| err("depth"))?)?;
            if depth == 0 || depth > 16 || !seen.insert(n) {
                return Err(err("depth"));
            }
            r.holders.insert(n);
            for _ in 0..depth {
                r.model.acquire(LockKey::new(key), n, m);
            }
        }
    }
    Ok(r)
}
fn projected(r: &Replay) -> Value {
    let mut result = Vec::new();
    for key in r.modes.keys() {
        let mut hs = Vec::new();
        for holder in &r.holders {
            let mut copy = r.model.clone();
            let mut depth = 0;
            loop {
                match copy.release(&LockKey::new(key), *holder) {
                    ReleaseAction::Missing => break,
                    ReleaseAction::Decremented => depth += 1,
                    ReleaseAction::ReleasedOs => {
                        depth += 1;
                        break;
                    }
                }
            }
            if depth > 0 {
                hs.push(json!({"holder":holder.to_string(),"depth":depth.to_string()}));
            }
        }
        if !hs.is_empty() {
            // A fresh holder can join only a shared entry. Probe a clone so
            // the registry being projected remains unchanged.
            let fresh = (0..)
                .find(|h| !r.holders.contains(h))
                .expect("fresh holder");
            let action = r
                .model
                .clone()
                .acquire(LockKey::new(key), fresh, LockMode::Shared);
            let mode = if action == AcquireAction::JoinedShared {
                "shared"
            } else {
                "exclusive"
            };
            result.push(json!([key,{"mode":mode,"holders":hs}]));
        }
    }
    json!(result)
}
fn acquire(v: &Value) -> Result<Value, AdapterError> {
    let mut r = replay(v.get("reg").ok_or_else(|| err("reg"))?)?;
    let key = s(v, "key")?;
    if key.is_empty() || !key.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err(err("key"));
    }
    let h = id(v.get("holder").ok_or_else(|| err("holder"))?)?;
    let m = mode(s(v, "mode")?)?;
    r.holders.insert(h);
    let action = r.model.acquire(LockKey::new(key), h, m);
    if action == AcquireAction::AcquiredOs {
        r.modes.insert(key.into(), m);
    }
    let a = match action {
        AcquireAction::AcquiredOs => "acquiredOs",
        AcquireAction::Reentered => "reentered",
        AcquireAction::JoinedShared => "joinedShared",
        AcquireAction::Contended => "contended",
    };
    Ok(json!([projected(&r), a]))
}
fn release(v: &Value) -> Result<Value, AdapterError> {
    let mut r = replay(v.get("reg").ok_or_else(|| err("reg"))?)?;
    let key = s(v, "key")?;
    let h = id(v.get("holder").ok_or_else(|| err("holder"))?)?;
    let a = match r.model.release(&LockKey::new(key), h) {
        ReleaseAction::Missing => "notHeld",
        ReleaseAction::Decremented => "decremented",
        ReleaseAction::ReleasedOs => "releasedOs",
    };
    Ok(json!([projected(&r), a]))
}
fn actions(v: &Value) -> Result<Value, AdapterError> {
    let mut r = replay(v.get("reg").ok_or_else(|| err("reg"))?)?;
    let key = LockKey::new(s(v, "key")?);
    let order = v
        .get("order")
        .and_then(Value::as_array)
        .ok_or_else(|| err("order"))?;
    let mut result = Vec::new();
    for h in order {
        result.push(r.model.release(&key, id(h)?) == ReleaseAction::ReleasedOs);
    }
    Ok(json!(result))
}
fn normalize(v: &Value) -> Option<Value> {
    let mut keys = BTreeMap::new();
    for p in v.as_array()? {
        let p = p.as_array()?;
        let key = p.first()?.as_str()?;
        let e = p.get(1)?;
        let mut hs = BTreeMap::new();
        for h in e.get("holders")?.as_array()? {
            hs.insert(
                h.get("holder")?.as_str()?.to_string(),
                h.get("depth")?.as_str()?.to_string(),
            );
        }
        keys.insert(key.to_string(), json!({"mode":e.get("mode")?,"holders":hs}));
    }
    Some(json!(keys))
}
fn registry_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    match (actual.as_array(), expected.as_array()) {
        (Some(a), Some(e)) if a.len() == 2 && e.len() == 2 => {
            a[1] == e[1]
                && matches!((normalize(&a[0]), normalize(&e[0])), (Some(left), Some(right)) if left == right)
        }
        _ => false,
    }
}
