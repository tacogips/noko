//! Exhaustive partial-publication retry decisions.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "normalizeAsciiShape" {
        return [0u64, 1999, 2000, 2001, 199_999, 200_000, 200_001]
            .into_iter()
            .map(|units| json!({"units":units.to_string()}))
            .collect();
    }
    if function == "legacyAdmission" {
        let mut cases = Vec::new();
        for operation in ["unknown", "uploadLocalFile", "publishPage"] {
            for key in [
                None,
                Some("mixed"),
                Some("rootsValid"),
                Some("knownKeys"),
                Some("required"),
                Some("kindValid"),
                Some("contentValid"),
                Some("pathValid"),
                Some("attachmentsValid"),
            ] {
                let mut case = json!({"operation":operation,"mixed":false,"rootsValid":true,"knownKeys":true,"required":true,"kindValid":true,"contentValid":true,"pathValid":true,"attachmentsValid":true});
                if let Some(key) = key {
                    case[key] = json!(key == "mixed");
                }
                cases.push(case);
            }
        }
        return cases;
    }
    if function == "decodeProperty" {
        return [
            "",
            "ordinary",
            "%",
            "%2",
            "%GG",
            "%00",
            "%2f",
            "%FF",
            "%C3%A9",
            "😀",
            "%F0%9F%98%80",
            "%C0%AF",
            "+",
        ]
        .into_iter()
        .map(|input| json!({"input":input}))
        .collect();
    }
    if function == "deferChildren" {
        return [
            (2, "paragraph", 1),
            (3, "paragraph", 1),
            (2, "column_list", 1),
            (1, "table", 100),
            (1, "table", 101),
            (3, "paragraph", 0),
        ]
        .into_iter()
        .map(|(depth, kind, count)| defer_fixture(depth, kind, count))
        .collect();
    }
    if function == "notionBlockChunks" {
        return vec![
            vec![],
            vec![chunk_fixture("", 0); 100],
            vec![chunk_fixture("", 0); 101],
            vec![chunk_fixture("x", 900)],
            vec![chunk_fixture("x", 901)],
        ]
        .into_iter()
        .map(|blocks| json!({"blocks":blocks}))
        .collect();
    }
    if function == "splitRichText" {
        return [
            String::new(),
            "x".repeat(2000),
            "x".repeat(2001),
            format!("{}😀x", "x".repeat(1999)),
        ]
        .into_iter()
        .map(|text| json!({"text":text}))
        .collect();
    }
    if function == "readRequestAccepted" {
        let mut cases = Vec::new();
        for search in [false, true] {
            for uuid in [false, true] {
                for op in [false, true] {
                    for keys in [false, true] {
                        for size in [None, Some("0"), Some("1"), Some("100"), Some("101")] {
                            for cursor in [None, Some(""), Some("cursor")] {
                                cases.push(json!({"search":search,"uuidParsed":uuid,"knownOperation":op,"knownKeys":keys,"pageSize":size,"cursor":cursor}));
                            }
                        }
                    }
                }
            }
        }
        cases
    } else if function == "partialPublishRetryable" {
        [false, true]
            .into_iter()
            .flat_map(|succeeded| {
                [false, true]
                    .into_iter()
                    .map(move |retryable| json!({"succeeded":succeeded,"retryable":retryable}))
            })
            .collect()
    } else if function == "pagePathValid" {
        vec![
            json!({"titles":[]}),
            json!({"titles":[""]}),
            json!({"titles":["ordinary"]}),
            json!({"titles":["a/b"]}),
            json!({"titles":["x".repeat(2000)]}),
            json!({"titles":["x".repeat(2001)]}),
            json!({"titles":vec!["x";10]}),
            json!({"titles":vec!["x";11]}),
        ]
    } else {
        vec![]
    }
}
fn defer_fixture(depth: usize, kind: &str, count: usize) -> Value {
    let bytes = serde_json::to_vec(&vec![Value::Null; count]).map_or(0, |value| value.len());
    json!({"depth":depth.to_string(), "kind":kind, "count":count.to_string(),
        "descendants":count.to_string(), "bytes":bytes.to_string()})
}
fn chunk_fixture(payload: &str, nested: usize) -> Value {
    let value = json!({"type":"paragraph", "paragraph":{"children":vec![Value::Null; nested]}, "payload":payload});
    let bytes = serde_json::to_vec(&value).map_or(0, |data| data.len());
    json!({"payload":payload,"bytes":bytes.to_string(),"nested":nested.to_string()})
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "normalizeAsciiShape" {
        return Some(
            (0u64..=200_001)
                .prop_map(|units| json!({"units":units.to_string()}))
                .boxed(),
        );
    }
    if function == "legacyAdmission" {
        return Some(
            (
                proptest::sample::select(vec!["unknown", "uploadLocalFile", "publishPage"]),
                any::<[bool; 8]>(),
            )
                .prop_map(|(operation, flags)| {
                    json!({"operation":operation,"mixed":flags[0],"rootsValid":flags[1],
                        "knownKeys":flags[2],"required":flags[3],"kindValid":flags[4],
                        "contentValid":flags[5],"pathValid":flags[6],"attachmentsValid":flags[7]})
                })
                .boxed(),
        );
    }
    if function == "decodeProperty" {
        return Some(
            "[a-zA-Z0-9%+]{0,32}"
                .prop_map(|input| json!({"input":input}))
                .boxed(),
        );
    }
    if function == "deferChildren" {
        return Some(
            (
                1usize..=3,
                prop::sample::select(vec!["paragraph", "table", "column", "column_list"]),
                0usize..=101,
            )
                .prop_map(|(depth, kind, count)| defer_fixture(depth, kind, count))
                .boxed(),
        );
    }
    if function == "notionBlockChunks" {
        return Some(proptest::collection::vec(("[a-z]{0,20}", 0usize..8), 0..105)
            .prop_map(|items| json!({"blocks":items.into_iter().map(|(payload, nested)| chunk_fixture(&payload, nested)).collect::<Vec<_>>()})).boxed());
    }
    if function == "splitRichText" {
        return Some(
            (0usize..2100, "[a-z😀]{0,20}")
                .prop_map(
                    |(count, suffix)| json!({"text":format!("{}{suffix}", "x".repeat(count))}),
                )
                .boxed(),
        );
    }
    if function == "readRequestAccepted" {
        return Some(proptest::sample::select(boundaries(function)).boxed());
    }
    if function == "pagePathValid" {
        return Some(
            proptest::collection::vec("[a-z/]{0,12}", 0..13)
                .prop_map(|titles| json!({"titles":titles}))
                .boxed(),
        );
    }
    (function == "partialPublishRetryable").then(|| {
        (any::<bool>(), any::<bool>())
            .prop_map(|(succeeded, retryable)| json!({"succeeded":succeeded,"retryable":retryable}))
            .boxed()
    })
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "partialPublishRetryable").then_some(4)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.NotionOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
