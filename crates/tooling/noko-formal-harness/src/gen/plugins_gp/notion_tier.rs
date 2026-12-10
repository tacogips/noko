//! Inputs for Notion policy adapters.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "maxUploadBytes" => vec![json!({})],
        "notionLinkedCrates" => ["reader", "writer"].into_iter().map(|role| json!({"a":{"kind":role,"fields":{}}})).collect(),
        "resolveUploadPath" => [false, true].into_iter().flat_map(|is_absolute| [json!([]), json!(["ignored"])].into_iter().map(move |cwd| json!({"workflowWorkingDir":["work"], "pluginCwd":cwd, "isAbsolute":is_absolute, "target":["file"]}))).collect(),
        "checkConfinedUploadPath" => confined_cases(),
        "validatePagePath" => vec![json!({"titles":[],"scanPages":"0"}), json!({"titles":["a/b"],"scanPages":"0"}), json!({"titles":[""],"scanPages":"0"}), json!({"titles":["Title"],"scanPages":"100"}), json!({"titles":["Title"],"scanPages":"101"}), json!({"titles":vec!["x"; 10],"scanPages":"0"}), json!({"titles":vec!["x"; 11],"scanPages":"0"})],
        "inAnyRoot" => vec![json!({"roots":[],"p":["a"]}), json!({"roots":[[]],"p":["a"]}), json!({"roots":[["a"]],"p":["a","b"]}), json!({"roots":[["a"]],"p":["ab"]})],
        "isPathPrefix" => vec![json!({"a":[],"a_1":["a"]}), json!({"a":["a"],"a_1":["a","b"]}), json!({"a":["a"],"a_1":["ab"]}), json!({"a":["a","b"],"a_1":["a"]})],
        "validPublishChunk" => [(0, 0, 0), (100, 900, 399_488), (101, 0, 0), (1, 901, 0), (1, 0, 399_489)]
            .into_iter().map(|(top, nested, bytes)| json!({"topBlocks":top.to_string(), "totalNestedBlocks":nested.to_string(), "utf8Bytes":bytes.to_string()})).collect(),
        "checkLoopbackRequest" => ["localhost:80", "127.0.0.1:80", "localhost.evil:80"].into_iter().flat_map(|host| [false, true].into_iter().flat_map(move |origin| [None, Some("token")].into_iter().flat_map(move |token| [None, Some("Bearer token"), Some("Bearer wrong")].into_iter().map(move |auth| json!({"r":{"method":"POST","path":"/graphql","host":host,"hasOrigin":origin,"hasTransferEncoding":false,"hasContentLength":true,"expectedToken":token,"authHeader":auth}}))))).collect(),
        "isLoopbackHost" => ["localhost:80", "127.0.0.1:80", "localhost.evil:80", "127.0.0.2:80"].into_iter().map(|h|json!({"h":h})).collect(),
        "publishPagePartialDisposition" => [false, true].into_iter().flat_map(|succeeded| [false, true].into_iter().flat_map(move |retryable| [None, Some("1"), Some("86400")].into_iter().flat_map(move |retry_after| ["notDispatched", "rejected", "unknown"].into_iter().map(move |outcome| json!({"nonIdempotentSucceeded":succeeded,"base":{"retryable":retryable,"retryAfter":retry_after,"outcome":{"kind":outcome,"fields":{}}}}))))).collect(),
        "notionAllows" => notion_domain(),
        "classifyNotionFailure" => {
            let mut cases = Vec::new();
            for outcome in [
                None,
                Some("notDispatched"),
                Some("rejected"),
                Some("unknown"),
            ] {
                for status in [None, Some(409), Some(429), Some(500)] {
                    for code in [
                        None,
                        Some("rate_limited"),
                        Some("conflict_error"),
                        Some("other"),
                    ] {
                        cases.push(json!({"isMutation": false, "httpxOutcome": outcome.map(|kind| json!({"kind":kind,"fields":{}})), "status": status.map(|n: u16| n.to_string()), "code": code}));
                    }
                }
            }
            cases
        }
        "safeFilename" => ["", "a/b", "a\\b", "a\"b", "hello", &"a".repeat(201)]
            .into_iter()
            .map(|s| json!({"s":s}))
            .collect(),
        "trustedFileUrl" => [
            "prod-files-secure.s3.us-west-2.amazonaws.com",
            "example.test",
        ]
        .into_iter()
        .flat_map(|host| {
            ["https", "http"]
                .into_iter()
                .map(move |scheme| json!({"scheme":scheme,"host":host,"allowedHosts":[host]}))
        })
        .collect(),
        "validRetryAfter" => [0u64, 1, 86400, 86401, u32::MAX as u64]
            .into_iter()
            .map(|n| json!({"sec":n.to_string()}))
            .collect(),
        _ => Vec::new(),
    }
}
fn confined_cases() -> Vec<Value> {
    let mut cases = [0, 1].into_iter().map(|size| json!({"hostRoots":[["home"]], "baseRoots":[["home"]], "requestedRoots":[], "targetPath":["home","file"], "isRegularFile":true, "sizeBytes":size.to_string()})).collect::<Vec<_>>();
    for requested in [json!([]), json!([["allowed"]]), json!([["outside"]])] {
        for target in ["work", "allowed", "outside"] {
            for (regular, size) in [
                (true, 0),
                (true, 1),
                (true, 20 * 1024 * 1024 + 1),
                (false, 0),
            ] {
                cases.push(json!({"hostRoots":[["work"],["allowed"]], "baseRoots":[["work"]], "requestedRoots":requested, "targetPath":[target,"file"], "isRegularFile":regular, "sizeBytes":size.to_string()}));
            }
        }
    }
    cases
}
fn notion_domain() -> Vec<Value> {
    let ops = [
        json!({"kind":"queryOp","fields":{}}),
        json!({"kind":"mutationOp","fields":{"destructive":false}}),
        json!({"kind":"mutationOp","fields":{"destructive":true}}),
        json!({"kind":"publishPage","fields":{}}),
        json!({"kind":"uploadLocalFile","fields":{}}),
    ];
    ["reader", "writer"]
        .into_iter()
        .flat_map(|role| {
            ops.clone()
                .into_iter()
                .map(move |a| json!({"role":{"kind":role,"fields":{}},"a":a}))
        })
        .collect()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "maxUploadBytes" => Some(Just(json!({})).boxed()),
        "notionLinkedCrates" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "resolveUploadPath" => Some((any::<bool>(), "[a-z]{1,12}").prop_map(|(absolute, cwd)| json!({"workflowWorkingDir":["work"], "pluginCwd":[cwd], "isAbsolute":absolute, "target":["file"]})).boxed()),
        "checkConfinedUploadPath" => Some(proptest::sample::select(confined_cases()).boxed()),
        "validatePagePath" => Some(proptest::collection::vec("[a-z/]{0,12}", 0..13).prop_map(|titles| json!({"titles":titles,"scanPages":"0"})).boxed()),
        "inAnyRoot" => Some(
            (
                proptest::collection::vec(proptest::collection::vec("[a-z0-9]{1,8}", 0..4), 0..4),
                proptest::collection::vec("[a-z0-9]{1,8}", 0..4),
            )
                .prop_map(|(roots, path)| json!({"roots":roots,"p":path}))
                .boxed(),
        ),
        "isPathPrefix" => Some(
            (
                proptest::collection::vec("[a-z0-9]{1,8}", 0..4),
                proptest::collection::vec("[a-z0-9]{1,8}", 0..4),
            )
                .prop_map(|(root, path)| json!({"a":root,"a_1":path}))
                .boxed(),
        ),
        "validPublishChunk" => Some((0u32..=102, 0u32..=902, 0u32..=400_000).prop_map(|(top, nested, bytes)| json!({"topBlocks":top.to_string(), "totalNestedBlocks":nested.to_string(), "utf8Bytes":bytes.to_string()})).boxed()),
        "checkLoopbackRequest" => Some(
            ("[a-z0-9]{1,12}", any::<bool>(), any::<bool>(), 0u8..3)
                .prop_map(|(token, origin, require_token, auth)| {
                    let authorization = match auth {
                        0 => None,
                        1 => Some(format!("Bearer {token}")),
                        _ => Some(format!("Bearer {token}wrong")),
                    };
                    json!({"r":{"method":"POST","path":"/graphql","host":"localhost:80","hasOrigin":origin,"hasTransferEncoding":false,"hasContentLength":true,"expectedToken":require_token.then_some(token),"authHeader":authorization}})
                })
                .boxed(),
        ),
        "isLoopbackHost" => Some(prop_oneof![Just("localhost:80".to_owned()), Just("127.0.0.1:80".to_owned()), "[a-z0-9]{1,15}".prop_map(|s|format!("{s}.test:80"))].prop_map(|h|json!({"h":h})).boxed()),
        "publishPagePartialDisposition" => Some((any::<bool>(), any::<bool>(), proptest::option::of(any::<u64>()), 0u8..3).prop_map(|(succeeded, retryable, retry_after, outcome)| json!({"nonIdempotentSucceeded":succeeded,"base":{"retryable":retryable,"retryAfter":retry_after.map(|n| n.to_string()),"outcome":{"kind":(["notDispatched", "rejected", "unknown"][usize::from(outcome)]),"fields":{}}}})).boxed()),
        "notionAllows" => Some(proptest::sample::select(notion_domain()).boxed()),
        "classifyNotionFailure" => Some((any::<bool>(), 0u8..4, proptest::option::of(prop_oneof![Just(409u16), Just(429u16), Just(500u16), any::<u16>()]), proptest::option::of(prop_oneof![Just("rate_limited".to_string()), Just("conflict_error".to_string()), "[a-z_]{0,16}".prop_map(|s| s)])).prop_map(|(mutation, outcome, status, code)| json!({"isMutation":mutation, "httpxOutcome":match outcome { 0 => Value::Null, 1 => json!({"kind":"notDispatched","fields":{}}), 2 => json!({"kind":"rejected","fields":{}}), _ => json!({"kind":"unknown","fields":{}}) }, "status":status.map(|n| n.to_string()), "code":code})).boxed()),
        "safeFilename" => Some("[a-zA-Z0-9./_\\\"-]{0,40}".prop_map(|s| json!({"s":s})).boxed()),
        "trustedFileUrl" => Some(("[a-z0-9]{1,12}\\.test", any::<bool>(), any::<bool>()).prop_map(|(host, https, allowed)| json!({"scheme":if https {"https"} else {"http"}, "allowedHosts":if allowed {vec![host.clone()]} else {vec![]}, "host":host})).boxed()),
        "validRetryAfter" => Some(prop_oneof![0u32..=100000, any::<u32>()].prop_map(|n| json!({"sec":n.to_string()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "maxUploadBytes" => Some(1),
        "notionLinkedCrates" => Some(2),
        "checkConfinedUploadPath" => Some(38),
        "notionAllows" => Some(10),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    matches!(
        function,
        "maxUploadBytes" | "notionLinkedCrates" | "notionAllows" | "checkConfinedUploadPath"
    )
    .then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.NotionTier",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linked_crates_generator_covers_both_roles() {
        let expected = vec![
            json!({"a":{"kind":"reader","fields":{}}}),
            json!({"a":{"kind":"writer","fields":{}}}),
        ];
        assert_eq!(boundaries("notionLinkedCrates"), expected);
        assert_eq!(exhaustive_domain_size("notionLinkedCrates"), Some(2));
        assert_eq!(exhaustive_domain("notionLinkedCrates"), Some(expected));
        assert!(strategy("notionLinkedCrates").is_some());
    }
}
