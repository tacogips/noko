use proptest::prelude::*;
use serde_json::{Value, json};

const DECISIONS: [&str; 4] = ["accepted", "rejected", "needsWork", "skipped"];
const STEPS: [&str; 4] = ["a", "b", "c", "d"];

fn variant(kind: &str) -> Value {
    json!({"kind": kind, "fields": {}})
}
fn decision() -> impl Strategy<Value = Value> {
    proptest::sample::select(DECISIONS.to_vec()).prop_map(variant)
}
fn nat(range: std::ops::Range<u8>) -> impl Strategy<Value = String> {
    range.prop_map(|n| n.to_string())
}
fn optional_nat(range: std::ops::Range<u8>) -> impl Strategy<Value = Option<String>> {
    proptest::option::of(nat(range))
}
fn fingerprints() -> impl Strategy<Value = Value> {
    proptest::sample::select(vec![
        json!([]),
        json!(["a"]),
        json!(["b"]),
        json!(["a", "b"]),
    ])
}
/// Edges between known steps; a null target is a cross-workflow dispatch.
fn edge() -> impl Strategy<Value = Value> {
    let target = prop_oneof![
        9 => proptest::sample::select(STEPS.to_vec()).prop_map(|s| json!(s)),
        1 => Just(Value::Null),
    ];
    (
        proptest::sample::select(STEPS.to_vec()),
        target,
        proptest::bool::weighted(0.85),
    )
        .prop_map(|(source, target, unconditional)| {
            json!({"source": source, "target": target, "unconditional": unconditional})
        })
}
fn corridor(selected: BoxedStrategy<Value>) -> BoxedStrategy<Value> {
    (
        proptest::collection::vec(edge(), 0..6),
        proptest::sample::subsequence(STEPS.to_vec(), 0..3),
        proptest::sample::select(STEPS.to_vec()),
        selected,
    )
        .prop_map(|(edges, gates, origin, selected)| {
            json!({"edges": edges, "steps": STEPS, "gates": gates, "origin": origin, "selected": selected})
        })
        .boxed()
}
pub fn boundaries(_: &str) -> Vec<Value> {
    Vec::new()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    Some(match function {
        "recordGateVisit" => (
            (nat(0..6), nat(0..6), nat(0..8), nat(0..8), nat(0..8)),
            proptest::option::of(fingerprints()),
            any::<bool>(),
            decision(),
            fingerprints(),
        )
            .prop_map(|((mv, mr, visits, blocking, rounds), last, stalled, decision, current)| {
                json!({"maxVisits": mv, "maxRepeated": mr, "st": {"visits": visits,
                    "blockingVisitCount": blocking, "repeatedRounds": rounds,
                    "lastRejectedFingerprints": last, "stalled": stalled},
                    "decision": decision, "fingerprints": current})
            })
            .boxed(),
        "normalizeDecision" => (
            proptest::option::of((
                proptest::option::of(decision()),
                optional_nat(0..3),
                optional_nat(0..3),
            )),
            decision(),
            nat(0..4),
            nat(0..4),
        )
            .prop_map(|(required, decision, high, medium)| {
                let required = required.map(|(expected, max_high, max_medium)| {
                    json!({"expected": expected, "maxHigh": max_high, "maxMedium": max_medium})
                });
                json!({"required": required, "decision": decision, "high": high, "medium": medium})
            })
            .boxed(),
        "selectCorridor" => corridor(
            proptest::option::of(proptest::collection::vec(edge(), 0..2))
                .prop_map(|selected| json!(selected))
                .boxed(),
        ),
        "violationCorridor" => corridor(
            proptest::collection::vec(edge(), 0..2)
                .prop_map(|selected| json!(selected))
                .boxed(),
        ),
        "shouldRedirectToReserve" => (
            nat(0..20),
            nat(0..20),
            nat(0..8),
            optional_nat(0..12),
            proptest::bool::weighted(0.2),
        )
            .prop_map(|(maximum, visited, len, bound, inside)| {
                json!({"maximum": maximum, "visited": visited, "corridorLen": len,
                    "acyclicBound": bound, "currentInCorridor": inside})
            })
            .boxed(),
        "terminalReserve" => (0u16..1000)
            .prop_map(|n| json!({"corridorLen": n.to_string()}))
            .boxed(),
        "enforceBudget" => (
            (optional_nat(0..6), optional_nat(0..6), optional_nat(0..4)),
            (optional_nat(0..8), optional_nat(0..8), nat(0..6)),
            any::<bool>(),
            nat(0..3),
        )
            .prop_map(|((tokens, wall, attempts), (used, elapsed, attempt), fails, visited)| {
                json!({"cfg": {"maxTotalTokens": tokens, "maxWallClockMs": wall,
                    "maxSessionAttempts": attempts},
                    "usage": {"totalTokens": used, "wallClockMs": elapsed, "attemptNumber": attempt},
                    "onExceededFail": fails, "visited": visited})
            })
            .boxed(),
        // Finite domains are sampled until complete.
        _ => proptest::sample::select(exhaustive_domain(function)?).boxed(),
    })
}
const BOOLS: [bool; 2] = [false, true];

fn visit_decisions() -> Vec<Value> {
    let texts = [
        Value::Null,
        json!("accepted"),
        json!("rejected"),
        json!("skipped"),
        json!("needs_work"),
        json!("other"),
    ];
    let mut values = Vec::new();
    for has in BOOLS {
        for text in &texts {
            for gate in BOOLS {
                for skipped in BOOLS {
                    for advisory in BOOLS {
                        values.push(json!({"hasPayload": has, "text": text, "isGateStep": gate,
                            "skippedStatus": skipped, "advisoryFailed": advisory}));
                    }
                }
            }
        }
    }
    values
}
fn policies() -> Vec<Value> {
    let bounded =
        |kind: &str| json!({"kind": kind, "fields": {"maxVisits": "4", "maxRepeated": "2"}});
    vec![
        bounded("declared"),
        bounded("defaultPolicy"),
        variant("authoredInactive"),
        variant("disabled"),
    ]
}
fn guards(corridors: bool) -> Vec<Value> {
    let mut values = Vec::new();
    for policy in policies() {
        for fails in BOOLS {
            for gate in BOOLS {
                for violation in ["none", "gateVisitsExceeded", "repeatedFindingsStall"] {
                    let base = json!({"policy": policy, "onStallFail": fails, "isGateStep": gate,
                        "violation": variant(violation)});
                    if !corridors {
                        values.push(base);
                        continue;
                    }
                    for corridor in [json!([]), json!(["a"]), json!(["b", "a"])] {
                        let mut value = base.clone();
                        value["corridor"] = corridor;
                        values.push(value);
                    }
                }
            }
        }
    }
    values
}
fn routes() -> Vec<Value> {
    let optional = [Value::Null, json!(false), json!(true)];
    let mut values = Vec::new();
    for decision in ["needsWork", "needsReplan", "accepted", "other"] {
        for present in BOOLS {
            for goal in &optional {
                for always in &optional {
                    for work in &optional {
                        for replan in &optional {
                            values.push(
                                json!({"decision": variant(decision), "goalPresent": present,
                                "goal": goal, "flags": {"always": always, "needsWork": work,
                                "needsReplan": replan}}),
                            );
                        }
                    }
                }
            }
        }
    }
    values
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "visitDecision" => Some(visit_decisions()),
        "publicationGuard" => Some(guards(true)),
        "advisoryGuardFails" => Some(guards(false)),
        "reconcileRouting" => Some(routes()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|values| values.len())
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.LoopConvergence",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
