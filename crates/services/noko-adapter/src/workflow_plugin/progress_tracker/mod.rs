use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};
mod identity;
mod round_robin;

type Obj = Map<String, Value>;
type Result<T> = std::result::Result<T, AdapterError>;
fn invalid() -> AdapterError {
    AdapterError("invalid bounded progress state or observation".into())
}
fn keys(o: &Obj, allowed: &[&str]) -> bool {
    o.keys().all(|k| allowed.contains(&k.as_str()))
}
fn exact(o: &Obj, allowed: &[&str]) -> bool {
    o.len() == allowed.len() && keys(o, allowed)
}
fn boolean(o: &Obj, k: &str) -> Result<bool> {
    match o.get(k) {
        None => Ok(false),
        Some(Value::Bool(v)) => Ok(*v),
        _ => Err(invalid()),
    }
}
fn object(v: Option<&Value>) -> Result<Option<&Obj>> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Object(o)) => Ok(Some(o)),
        _ => Err(invalid()),
    }
}
fn id(v: Option<&Value>) -> Result<Option<String>> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if !s.is_empty() && s.len() <= 256 => Ok(Some(s.clone())),
        _ => Err(invalid()),
    }
}
fn ids(v: Option<&Value>, max: usize) -> Result<Vec<String>> {
    let a = v
        .and_then(Value::as_array)
        .filter(|a| a.len() <= max)
        .ok_or_else(invalid)?;
    let mut set = BTreeSet::new();
    let mut out = Vec::new();
    for v in a {
        let s = id(Some(v))?.ok_or_else(invalid)?;
        if !set.insert(s.clone()) {
            return Err(invalid());
        }
        out.push(s);
    }
    Ok(out)
}
fn count(v: Option<&Value>, max: usize) -> Result<usize> {
    v.and_then(Value::as_u64)
        .filter(|n| *n <= max as u64)
        .map(|n| n as usize)
        .ok_or_else(invalid)
}
fn counters(v: &Value) -> Result<BTreeMap<String, usize>> {
    let o = v
        .as_object()
        .filter(|o| o.len() <= 16)
        .ok_or_else(invalid)?;
    let mut result = BTreeMap::new();
    for (k, v) in o {
        if k.is_empty()
            || k.len() > 128
            || !k
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        {
            return Err(invalid());
        }
        result.insert(k.clone(), count(Some(v), 100_000)?);
    }
    Ok(result)
}
fn counter(
    config: &Obj,
    prior: Option<&Obj>,
    event: Option<&Obj>,
    maximum: usize,
) -> Result<Value> {
    let (mut n, mut observed, mut eligible, mut mins) = if let Some(s) = prior {
        if !exact(
            s,
            &[
                "version",
                "mode",
                "maximumTurns",
                "count",
                "observed",
                "eligible",
                "minimums",
            ],
        ) || s.get("version") != Some(&json!(1))
            || s.get("mode") != Some(&json!("decreasing-counters"))
            || s.get("maximumTurns") != Some(&json!(maximum))
            || config.contains_key("baseline")
        {
            return Err(invalid());
        }
        (
            count(s.get("count"), maximum)?,
            boolean(s, "observed")?,
            boolean(s, "eligible")?,
            counters(s.get("minimums").ok_or_else(invalid)?)?,
        )
    } else {
        (
            0,
            false,
            false,
            counters(config.get("baseline").unwrap_or(&json!({})))?,
        )
    };
    if let Some(e) = event {
        if !keys(e, &["counts", "pending", "accepted", "verified"]) {
            return Err(invalid());
        }
        let current = counters(e.get("counts").unwrap_or(&json!({})))?;
        let pending = boolean(e, "pending")?;
        let accepted = boolean(e, "accepted")?;
        let verified = boolean(e, "verified")?;
        if n >= maximum {
            eligible = false;
        } else {
            if current
                .keys()
                .chain(mins.keys())
                .collect::<BTreeSet<_>>()
                .len()
                > 16
            {
                return Err(invalid());
            }
            let comparable = current.keys().any(|k| mins.contains_key(k));
            let decreased = current
                .iter()
                .any(|(k, v)| mins.get(k).is_some_and(|old| v < old));
            eligible = accepted
                && (pending || current.values().any(|v| *v > 0))
                && (decreased || (!observed && !comparable && verified));
            for (k, v) in current {
                mins.entry(k).and_modify(|m| *m = (*m).min(v)).or_insert(v);
            }
            observed = true;
            n += 1;
        }
    }
    Ok(
        json!({"state":{"version":1,"mode":"decreasing-counters","maximumTurns":maximum,"count":n,"observed":observed,"eligible":eligible,"minimums":mins},"count":n,"canContinue":eligible && n<maximum}),
    )
}
fn run(config: &Obj) -> Result<Value> {
    if !keys(
        config,
        &[
            "mode",
            "state",
            "event",
            "baseline",
            "maximumTurns",
            "items",
            "budgetAvailable",
        ],
    ) || serde_json::to_vec(config).map_err(|_| invalid())?.len() > 1_000_000
    {
        return Err(invalid());
    }
    let maximum = match config.get("maximumTurns") {
        None => 64,
        v => count(v, 64).and_then(|n| if n > 0 { Ok(n) } else { Err(invalid()) })?,
    };
    let mode = config
        .get("mode")
        .and_then(Value::as_str)
        .ok_or_else(invalid)?;
    let prior = object(config.get("state"))?;
    let event = object(config.get("event"))?;
    if mode != "round-robin"
        && (config.contains_key("items") || config.contains_key("budgetAvailable"))
    {
        return Err(invalid());
    }
    let out = match mode {
        "identity-sweep" if !config.contains_key("baseline") => {
            identity::run(prior, event, maximum)?
        }
        "decreasing-counters" => counter(config, prior, event, maximum)?,
        "round-robin" if event.is_none() && !config.contains_key("baseline") => {
            round_robin::run(config, prior, maximum)?
        }
        _ => return Err(invalid()),
    };
    if serde_json::to_vec(&out).map_err(|_| invalid())?.len() > 1_000_000 {
        return Err(invalid());
    }
    Ok(out)
}
pub(super) fn execute(
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome> {
    if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
        return Err(invalid());
    }
    let empty = Map::new();
    let config = super::data::render_config(
        "noko/progress-tracker",
        authored.config.unwrap_or(&empty),
        &request.input,
    )?;
    let output = run(&config)?;
    if request.cancel.is_cancelled() {
        return Err(invalid());
    }
    Ok(NodeOutcome {
        output: json!({"when":{"always":true},"payload":output}),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn call(v: Value) -> Value {
        run(v.as_object().unwrap()).unwrap()
    }
    #[test]
    fn identity_chain_and_replay() {
        let a = call(
            json!({"mode":"identity-sweep","maximumTurns":4,"event":{"identity":"a","token":"v1","accepted":true,"advanced":true}}),
        );
        assert_eq!(a["excludedIds"], json!(["a"]));
        let b = call(
            json!({"mode":"identity-sweep","maximumTurns":4,"state":a["state"],"event":{"idle":true,"accepted":true}}),
        );
        assert_eq!(b["excludedIds"], json!([]));
        let c = call(
            json!({"mode":"identity-sweep","maximumTurns":4,"state":b["state"],"event":{"identity":"a","token":"v1","accepted":true,"advanced":true}}),
        );
        let d = call(
            json!({"mode":"identity-sweep","maximumTurns":4,"state":c["state"],"event":{"idle":true,"accepted":true}}),
        );
        assert_eq!(d["canContinue"], false);
    }
    #[test]
    fn counters_and_round_robin_chains() {
        let a = call(
            json!({"mode":"decreasing-counters","maximumTurns":2,"baseline":{"x":3},"event":{"counts":{"x":2},"accepted":true}}),
        );
        assert_eq!(a["canContinue"], true);
        let b = call(
            json!({"mode":"decreasing-counters","maximumTurns":2,"state":a["state"],"event":{"counts":{"x":1},"accepted":true}}),
        );
        assert_eq!(b["canContinue"], false);
        let items = json!([{"id":"a","eligible":false},{"id":"b","eligible":true}]);
        let x = call(json!({"mode":"round-robin","maximumTurns":3,"items":items}));
        assert_eq!(x["item"], "a");
        let y =
            call(json!({"mode":"round-robin","maximumTurns":3,"items":items,"state":x["state"]}));
        assert_eq!(y["item"], "b");
        let z =
            call(json!({"mode":"round-robin","maximumTurns":3,"items":items,"state":y["state"]}));
        assert_eq!(z["item"], "b");
        let end =
            call(json!({"mode":"round-robin","maximumTurns":3,"items":items,"state":z["state"]}));
        assert_eq!(end["reason"], "limit");
    }
    #[test]
    fn rejects_changes_and_bad_state() {
        let a = call(json!({"mode":"round-robin","items":[{"id":"a","eligible":true}]}));
        assert!(run(json!({"mode":"round-robin","maximumTurns":2,"items":[{"id":"a","eligible":true}],"state":a["state"]}).as_object().unwrap()).is_err());
        assert!(
            run(json!({"mode":"identity-sweep","state":a["state"]})
                .as_object()
                .unwrap())
            .is_err()
        );
        assert!(
            run(json!({"mode":"identity-sweep","state":{"version":1}})
                .as_object()
                .unwrap())
            .is_err()
        );
    }
}
