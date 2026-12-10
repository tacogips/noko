use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_routine::{
    OverlapDecision, OverlapPolicy, OverlapSettings, OverlapSource, OverlapState, ResolvedOverlap,
    RoutineError, RoutineRecord, RoutineStatus, record_run_completion, resolve_overlap,
};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Foundation.Routine",
        function: "selectSettings",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "resolveOverlap",
        }),
    },
    AdapterEntry {
        module: "Foundation.Routine",
        function: "resolveOverlap",
        kind: AdapterKind::KnownDivergence {
            call: resolve,
            relation: resolve_relation,
            finding: "P9-DIV-FOUNDATION-ROUTINE-01: Lean decodes an invalid unselected policy while Rust ignores it; Lean accepts selected caps above u32::MAX while Rust rejects them.",
            applies: resolve_divergence_applies,
        },
    },
    AdapterEntry {
        module: "Foundation.Routine",
        function: "maxActiveOf",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "admit",
        }),
    },
    AdapterEntry {
        module: "Foundation.Routine",
        function: "maxQueuedOf",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "admit",
        }),
    },
    AdapterEntry {
        module: "Foundation.Routine",
        function: "admit",
        kind: AdapterKind::KnownDivergence {
            call: admit_comparable,
            relation: oversized_admit_relation,
            finding: "P9-DIV-FOUNDATION-ROUTINE-CAP-ADMIT: Rust cannot decode caps above u32::MAX, while Lean admits natural numbers.",
            applies: oversized_resolved_cap,
        },
    },
    AdapterEntry {
        module: "Foundation.Routine",
        function: "completeOne",
        kind: AdapterKind::KnownDivergence {
            call: complete_comparable,
            relation: complete_relation,
            finding: "P9-DIV-FOUNDATION-ROUTINE-CAP-COMPLETE: Rust cannot decode caps above u32::MAX, while Lean accepts natural numbers.",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: "Foundation.Routine",
        function: "recordRunCompletion",
        kind: AdapterKind::Direct { call: completion },
    },
];
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn number(v: &Value) -> Result<i64, AdapterError> {
    v.as_str()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| AdapterError::Decode("integer".into()))
}
fn nat(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|_| AdapterError::Decode("natural".into()))
}
fn opt<T>(
    v: &Value,
    f: impl FnOnce(&Value) -> Result<T, AdapterError>,
) -> Result<Option<T>, AdapterError> {
    if v.is_null() {
        Ok(None)
    } else {
        f(v).map(Some)
    }
}
fn settings(v: &Value) -> Result<Option<OverlapSettings>, AdapterError> {
    opt(v, |v| {
        Ok(OverlapSettings {
            policy: opt(field(v, "policy")?, |p| {
                p.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| AdapterError::Decode("policy".into()))
            })?,
            max_queued_runs: opt(field(v, "maxQueuedRuns")?, number)?,
            max_concurrent_runs: opt(field(v, "maxConcurrentRuns")?, number)?,
        })
    })
}
fn resolve(v: &Value) -> Result<Value, AdapterError> {
    let b = settings(field(v, "binding")?)?;
    let w = settings(field(v, "workflow")?)?;
    let result = resolve_overlap(b.as_ref(), w.as_ref());
    match result {
        Ok(r) => Ok(json!({"ok": encode_resolved(&r)})),
        Err(RoutineError::InvalidMaxQueuedRuns(_)) => Ok(json!({"error":"invalidMaxQueued"})),
        Err(RoutineError::InvalidMaxConcurrentRuns(_)) => {
            Ok(json!({"error":"invalidMaxConcurrent"}))
        }
        Err(RoutineError::InvalidPolicy(_)) => Ok(json!({"ok": false, "error": "unknown policy"})),
        Err(e) => Err(AdapterError::Rust(e.to_string())),
    }
}
fn oversized_settings_cap(v: &Value) -> bool {
    ["maxQueuedRuns", "maxConcurrentRuns"].iter().any(|key| {
        v.get(*key).and_then(|n| n.as_str()).is_some_and(|n| {
            if n.is_empty() || !n.bytes().all(|b| b.is_ascii_digit()) {
                return false;
            }
            let n = n.trim_start_matches('0');
            let limit = "4294967295";
            n.len() > limit.len() || (n.len() == limit.len() && n > limit)
        })
    })
}
fn selected_settings(v: &Value) -> Option<&Value> {
    ["binding", "workflow"]
        .iter()
        .filter_map(|key| v.get(*key))
        .find(|settings| !settings["policy"].is_null())
}
fn resolve_divergence_applies(v: &Value) -> bool {
    unselected_policy_invalid(v) || selected_settings(v).is_some_and(oversized_settings_cap)
}
fn resolve_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    if selected_settings(args).is_some_and(oversized_settings_cap)
        && expected.get("ok").is_some_and(Value::is_object)
        && (actual == &json!({"error":"invalidMaxQueued"})
            || actual == &json!({"error":"invalidMaxConcurrent"}))
    {
        return true;
    }
    unselected_policy_relation(args, actual, expected) || actual == expected
}
fn oversized_resolved_cap(v: &Value) -> bool {
    v.get("r").is_some_and(oversized_settings_cap)
}
fn cap_error(
    call: fn(&Value) -> Result<Value, AdapterError>,
    v: &Value,
) -> Result<Value, AdapterError> {
    match call(v) {
        Err(AdapterError::Domain(reason)) if reason == "u32 cap" => Ok(json!({"error":"u32 cap"})),
        result => result,
    }
}
fn admit_comparable(v: &Value) -> Result<Value, AdapterError> {
    cap_error(admit, v)
}
fn complete_comparable(v: &Value) -> Result<Value, AdapterError> {
    cap_error(complete, v)
}
fn oversized_admit_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    oversized_resolved_cap(args)
        && actual == &json!({"error":"u32 cap"})
        && expected
            .as_array()
            .is_some_and(|a| a.len() == 2 && a[0].is_object() && a[1].is_string())
}
fn complete_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    if oversized_resolved_cap(args) {
        actual == &json!({"error":"u32 cap"}) && state(expected).is_ok()
    } else {
        promoted_relation(args, actual, expected)
    }
}
fn unselected_policy_invalid(v: &Value) -> bool {
    let (Ok(b), Ok(w)) = (
        field(v, "binding").and_then(settings),
        field(v, "workflow").and_then(settings),
    ) else {
        return false;
    };
    let invalid = |s: &OverlapSettings| {
        s.policy
            .as_deref()
            .is_some_and(|p| !["skip", "queue", "concurrent", "cancelRunning"].contains(&p))
    };
    b.as_ref()
        .is_some_and(|s| s.policy.is_some() && !invalid(s))
        && w.as_ref().is_some_and(invalid)
}
fn unselected_policy_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    // Lean rejects the unselected invalid policy while decoding; Rust validates only the
    // selected layer, so it either resolves it or rejects that layer's caps.
    expected == &json!({"ok": false, "error": "unknown policy"})
        && ((actual["ok"]["policy"] == args["binding"]["policy"]
            && actual["ok"]["source"] == "binding")
            || actual == &json!({"error":"invalidMaxQueued"})
            || actual == &json!({"error":"invalidMaxConcurrent"}))
}
fn encode_resolved(r: &ResolvedOverlap) -> Value {
    json!({"policy": match r.policy { OverlapPolicy::Skip=>"skip",OverlapPolicy::Queue=>"queue",OverlapPolicy::Concurrent=>"concurrent",OverlapPolicy::CancelRunning=>"cancelRunning" },"source":match r.source {OverlapSource::Binding=>"binding",OverlapSource::Workflow=>"workflow",OverlapSource::Default=>"default"},"maxQueuedRuns":r.max_queued_runs.map(|n| n.to_string()),"maxConcurrentRuns":r.max_concurrent_runs.map(|n| n.to_string())})
}
fn cap(v: &Value) -> Result<Option<u32>, AdapterError> {
    opt(v, |v| {
        u32::try_from(nat(v)?).map_err(|_| AdapterError::Domain("u32 cap".into()))
    })
}
fn resolved(v: &Value) -> Result<ResolvedOverlap, AdapterError> {
    Ok(ResolvedOverlap {
        policy: match field(v, "policy")?.as_str() {
            Some("skip") => OverlapPolicy::Skip,
            Some("queue") => OverlapPolicy::Queue,
            Some("concurrent") => OverlapPolicy::Concurrent,
            Some("cancelRunning") => OverlapPolicy::CancelRunning,
            _ => return Err(AdapterError::Decode("policy".into())),
        },
        source: match field(v, "source")?.as_str() {
            Some("binding") => OverlapSource::Binding,
            Some("workflow") => OverlapSource::Workflow,
            Some("default") => OverlapSource::Default,
            _ => return Err(AdapterError::Decode("source".into())),
        },
        max_queued_runs: cap(field(v, "maxQueuedRuns")?)?,
        max_concurrent_runs: cap(field(v, "maxConcurrentRuns")?)?,
    })
}
fn state(v: &Value) -> Result<OverlapState, AdapterError> {
    Ok(OverlapState {
        active: u32::try_from(nat(field(v, "active")?)?)
            .map_err(|_| AdapterError::Domain("active".into()))?,
        queued: u32::try_from(nat(field(v, "queued")?)?)
            .map_err(|_| AdapterError::Domain("queued".into()))?,
    })
}
fn admit(v: &Value) -> Result<Value, AdapterError> {
    let r = resolved(field(v, "r")?)?;
    let mut s = state(field(v, "st")?)?;
    if s.active == u32::MAX
        && r.policy == OverlapPolicy::Concurrent
        && r.max_concurrent_runs.is_none()
    {
        return Err(AdapterError::Domain("active overflow".into()));
    }
    let d = s.admit(&r);
    Ok(
        json!([{"active":s.active.to_string(),"queued":s.queued.to_string()},match d {OverlapDecision::StartNow=>"startNow",OverlapDecision::SkipRun=>"skipRun",OverlapDecision::CancelAndStart=>"cancelAndStart",OverlapDecision::Enqueue=>"enqueue",OverlapDecision::RejectQueueFull=>"rejectQueueFull"}]),
    )
}
fn complete(v: &Value) -> Result<Value, AdapterError> {
    let r = resolved(field(v, "r")?)?;
    let mut s = state(field(v, "st")?)?;
    Ok(json!(s.complete_one(&r)))
}
fn promoted_relation(v: &Value, a: &Value, e: &Value) -> bool {
    let Ok(before) = field(v, "st").and_then(state) else {
        return false;
    };
    let Ok(after) = state(e) else { return false };
    a.as_bool() == Some(before.active > 0 && before.queued > after.queued)
        && after.active
            == if before.active > 0 && before.queued == 0 {
                before.active - 1
            } else {
                before.active
            }
        && after.queued
            == if before.active > 0 && before.queued > 0 {
                before.queued - 1
            } else {
                before.queued
            }
}
fn completion(v: &Value) -> Result<Value, AdapterError> {
    let c = field(v, "c")?;
    let at = number(field(v, "atSec")?)?;
    let old = opt(field(c, "lastRunAt")?, number)?;
    let count = nat(field(c, "runCount")?)?;
    if count == u64::MAX {
        return Err(AdapterError::Domain("run count overflow".into()));
    }
    let time = |n| {
        chrono::DateTime::from_timestamp(n, 0)
            .ok_or_else(|| AdapterError::Domain("timestamp".into()))
    };
    let at = time(at)?;
    let old = old.map(time).transpose()?;
    let mut record = RoutineRecord {
        id: String::new(),
        name: String::new(),
        task: String::new(),
        schedule: String::new(),
        workflow: String::new(),
        bot_id: None,
        remote: None,
        completion_criteria: None,
        timezone: None,
        deactivate_workflow_on_completion: false,
        overlap: None,
        instruction: None,
        status: RoutineStatus::Active,
        completed_at: None,
        completion_note: None,
        last_run_at: old,
        run_count: count,
        created_at: at,
        updated_at: at,
    };
    record_run_completion(&mut record, at);
    Ok(
        json!({"lastRunAt":record.last_run_at.map(|t|t.timestamp().to_string()),"runCount":record.run_count.to_string()}),
    )
}

#[cfg(test)]
mod tests {
    #[test]
    fn oversized_caps_are_compared_explicitly() {
        use serde_json::json;
        assert!(super::oversized_settings_cap(
            &json!({"maxQueuedRuns":"184467440737095516160"})
        ));
        assert!(!super::oversized_settings_cap(
            &json!({"maxQueuedRuns":"0004294967295"})
        ));
        assert!(!super::oversized_settings_cap(
            &json!({"maxQueuedRuns":"-4294967296"})
        ));
        let args = json!({"binding":{"policy":"queue","maxQueuedRuns":"4294967296","maxConcurrentRuns":null},"workflow":null});
        let expected = json!({"ok":{"policy":"queue","source":"binding","maxQueuedRuns":"4294967296","maxConcurrentRuns":null}});
        assert!(super::resolve_divergence_applies(&args));
        assert!(super::resolve_relation(
            &args,
            &super::resolve(&args).unwrap(),
            &expected
        ));
        let args = json!({"r":{"policy":"queue","source":"binding","maxQueuedRuns":"4294967296","maxConcurrentRuns":null},"st":{"active":"1","queued":"0"}});
        let actual = super::admit_comparable(&args).unwrap();
        assert!(super::oversized_admit_relation(
            &args,
            &actual,
            &json!([{"active":"1","queued":"1"},"enqueue"])
        ));
        assert!(!super::oversized_admit_relation(
            &args,
            &actual,
            &json!(null)
        ));
        let actual = super::complete_comparable(&args).unwrap();
        assert!(super::complete_relation(
            &args,
            &actual,
            &json!({"active":"0","queued":"0"})
        ));
    }

    #[test]
    fn replay_foundation_routine_vectors() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Foundation.Routine.jsonl");
        crate::vectors::replay_vectors(&path).unwrap();
    }
}
