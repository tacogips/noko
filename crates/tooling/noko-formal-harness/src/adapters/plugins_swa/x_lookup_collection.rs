use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_x_read::post_availability::lookup_availability;
use serde_json::{Value, json};

const MODULE: &str = "Plugins.SocialWebApple.XLookupCollection";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "dispatches",
        kind: AdapterKind::Direct { call: dispatches },
    },
    AdapterEntry {
        module: MODULE,
        function: "returnedIds",
        kind: AdapterKind::Relational {
            call: returned,
            relation: ids_projection,
            why: "Project available IDs from the response-local availability records; selection by limit and acceptance is reproduced by the adapter; Rust supplies deduplication, ordering and classification, and the model omits status and reason metadata.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "pendingIds",
        kind: AdapterKind::Relational {
            call: pending,
            relation: ids_projection,
            why: "Project nonreturned IDs from response-local availability records; selection by limit and acceptance is reproduced by the adapter; Rust supplies deduplication, ordering and classification, and the model omits status and reason metadata.",
        },
    },
];

// The collector receives an injected reader; observe its typed provider plans.
fn dispatches(input: &Value) -> Result<Value, AdapterError> {
    use noko_clock::{FakeClock, InstantUtc};
    use noko_plugin_x_read::{
        account_me::AccountProfile,
        collect::LookupCollection,
        recent_search::execute::{ReadOutcome, ReadPage, RecentSearchError},
        sdk_reader::ReadPlan,
    };
    use std::time::Duration;
    use tokio::time::Instant;
    use tokio_util::sync::CancellationToken;

    let admitted = input["admitted"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("admitted".into()))?;
    let ready = input["canLookup"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("canLookup".into()))?;
    let owner = input["owner"]["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("owner".into()))?;
    if !["verified", "mismatch", "unavailable"].contains(&owner) {
        return Err(AdapterError::Domain("owner".into()));
    }
    let ids: Vec<String> = serde_json::from_value(input["requested"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let symbolic = ids == ["a"];
    if !symbolic
        && (ids.len() > 101
            || ids
                .iter()
                .enumerate()
                .any(|(i, id)| id != &(101 + i).to_string()))
    {
        return Err(AdapterError::Domain(
            "fixture supports up to 101 sequential IDs".into(),
        ));
    }
    let actual_ids = if symbolic {
        vec!["101".to_owned()]
    } else {
        ids.clone()
    };
    let config = json!({"mode":"lookup", "ids":actual_ids, "expectedHandle":"fixture_owner", "expectedAccount":"7"});
    let mut calls = Vec::new();
    if let Ok(collector) = LookupCollection::parse(&config, if admitted { 8_000_000 } else { 1 }) {
        let clock = FakeClock::new(
            "2026-10-23T00:00:00Z"
                .parse::<InstantUtc>()
                .map_err(|e| AdapterError::Rust(e.to_string()))?,
        );
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let cancel = CancellationToken::new();
        runtime.block_on(async {
            let _outcome = collector
                .collect_with(
                    &clock,
                    Instant::now() + Duration::from_secs(5),
                    &cancel,
                    async |plan| match plan {
                        ReadPlan::AccountMe(_) => {
                            calls.push(json!({"kind":"accountMe", "fields":{}}));
                            if !ready {
                                cancel.cancel();
                            }
                            if owner == "unavailable" {
                                Err(RecentSearchError::Transport).into()
                            } else {
                                Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
                                    id: if owner == "verified" { "7" } else { "8" }.into(),
                                    username: "fixture_owner".into(),
                                    name: "Fixture".into(),
                                })))
                                .into()
                            }
                        }
                        ReadPlan::PostLookup(plan) => {
                            let observed_ids: Vec<String> = plan
                                .request
                                .ids()
                                .iter()
                                .map(|id| {
                                    if symbolic && id == "101" {
                                        "a".to_owned()
                                    } else {
                                        id.clone()
                                    }
                                })
                                .collect();
                            calls.push(json!({"kind":"posts", "fields":{"ids":observed_ids}}));
                            Err(RecentSearchError::Transport).into()
                        }
                        _ => Err(RecentSearchError::Transport).into(),
                    },
                )
                .await;
        });
    }
    Ok(json!(calls))
}

fn classify(input: &Value, pending: bool) -> Result<Value, AdapterError> {
    let ids: Vec<String> = serde_json::from_value(input["ids"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let accepted: Vec<String> = serde_json::from_value(input["accepted"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let limit = input["limit"]
        .as_str()
        .and_then(|v| v.parse::<usize>().ok())
        .ok_or_else(|| AdapterError::Decode("invalid limit".into()))?;
    let selected: Vec<Value> = ids
        .iter()
        .take(limit)
        .filter(|id| accepted.contains(id))
        .map(|id| json!({"id":id}))
        .collect();
    let records = lookup_availability(&json!({"data": selected}), &selected, &ids);
    let records = serde_json::to_value(records).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let output = records
        .as_array()
        .ok_or_else(|| AdapterError::Rust("invalid availability serialization".into()))?
        .iter()
        .filter(|v| (v["status"] != "available") == pending)
        .map(|v| v["postId"].clone())
        .collect::<Vec<_>>();
    Ok(json!(output))
}
fn returned(input: &Value) -> Result<Value, AdapterError> {
    classify(input, false)
}
fn pending(input: &Value) -> Result<Value, AdapterError> {
    classify(input, true)
}
fn ids_projection(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

#[cfg(test)]
mod tests {
    #[test]
    fn collector_dispatches_follow_admission_and_owner() {
        for admitted in [false, true] {
            for count in 0..=2 {
                for owner in ["verified", "mismatch", "unavailable"] {
                    for ready in [false, true] {
                        let ids: Vec<String> = (0..count).map(|i| (101 + i).to_string()).collect();
                        let input = serde_json::json!({"admitted":admitted, "requested":ids, "owner":{"kind":owner,"fields":{}}, "canLookup":ready});
                        let mut expected = Vec::new();
                        if admitted && count != 0 {
                            expected.push(serde_json::json!({"kind":"accountMe","fields":{}}));
                            if owner == "verified" && ready {
                                expected
                                    .push(serde_json::json!({"kind":"posts","fields":{"ids":ids}}));
                            }
                        }
                        assert_eq!(
                            super::dispatches(&input).expect("lookup fixture"),
                            serde_json::json!(expected),
                            "{input}"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn dispatch_example_maps_symbolic_id_to_real_request() {
        let input = serde_json::json!({"admitted":true,"requested":["a"], "owner":{"kind":"verified","fields":{}}, "canLookup":true});
        assert_eq!(
            super::dispatches(&input).expect("example dispatch"),
            serde_json::json!([
                {"kind":"accountMe","fields":{}}, {"kind":"posts","fields":{"ids":["a"]}}
            ])
        );
    }

    #[test]
    fn replay_x_lookup_collection() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.XLookupCollection.jsonl");
        crate::vectors::replay_vectors(&path).expect("XLookupCollection vectors must replay");
    }
}
