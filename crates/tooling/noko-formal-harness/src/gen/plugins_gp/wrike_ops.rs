//! Exhaustive destination-presence cases for exclusive publication.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "resolverFieldAdmission" {
        return [false, true].into_iter().flat_map(|required| {
            [false, true].into_iter().flat_map(move |present| {
                [false, true].into_iter().map(move |unknown| json!({"required": required, "present": present, "unknown": unknown}))
            })
        }).collect();
    }
    if matches!(function, "oauthDeniedSpec" | "bodyLimitTerminalSpec") {
        vec![json!({})]
    } else if function == "requestPathAccepted" {
        [
            "", ".", "..", "normal", "a/b", "../other", "a?b", "a#b", "%2F", " ",
        ]
        .into_iter()
        .map(|id| json!({"id":id}))
        .chain(
            [65497, 65498, 65536]
                .into_iter()
                .map(|n| json!({"id":"x".repeat(n)})),
        )
        .collect()
    } else if function == "exactConfirmation" {
        vec![
            json!({"responseId":"requested","requestId":"requested"}),
            json!({"responseId":"different","requestId":"requested"}),
            json!({"responseId":"","requestId":"requested"}),
        ]
    } else if function == "correlationMarker" {
        [
            "", "abc", "a]b", "a\nb", "a b", "é", "😀", "\u{85}", "\u{9f}",
        ]
        .into_iter()
        .map(|event_id| json!({"eventId":event_id}))
        .collect()
    } else if function == "hasCorrelation" {
        [
            "before [noko-correlation:abc] after",
            "[riela-correlation:abc]",
            "[noko-correlation:abc1]",
            "text",
        ]
        .into_iter()
        .map(|description| json!({"description":description,"eventId":"abc"}))
        .chain(["é", "😀", "\u{85}", "\u{9f}"].into_iter().map(|id| json!({"description": format!("before [noko-correlation:{id}] after"), "eventId":id})))
        .collect()
    } else if function == "writeExclusive" {
        vec![json!({"existing": false}), json!({"existing": true})]
    } else if function == "graphqlLimits" {
        (1..=12)
            .flat_map(|roots| {
                (1..=10)
                    .map(move |depth| json!({"roots":roots.to_string(),"depth":depth.to_string()}))
            })
            .collect()
    } else {
        vec![]
    }
}

pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "resolverFieldAdmission" {
        return Some((any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(required, present, unknown)| json!({"required": required, "present": present, "unknown": unknown})).boxed());
    }
    if matches!(function, "oauthDeniedSpec" | "bodyLimitTerminalSpec") {
        return Some(Just(json!({})).boxed());
    }
    if function == "requestPathAccepted" {
        return Some(
            "[a-z0-9./?% ]{0,40}"
                .prop_map(|id| json!({"id":id}))
                .boxed(),
        );
    }
    if function == "exactConfirmation" {
        return Some(
            ("[a-z]{0,12}", "[a-z]{0,12}")
                .prop_map(|(response, request)| json!({"responseId":response,"requestId":request}))
                .boxed(),
        );
    }
    if function == "correlationMarker" {
        return Some(
            r"[a-z0-9\] ]{0,20}"
                .prop_map(|event_id| json!({"eventId":event_id}))
                .boxed(),
        );
    }
    if function == "hasCorrelation" {
        return Some(("[a-z]{0,12}", any::<bool>()).prop_map(|(id,embedded)|json!({"description":if embedded {format!("before [noko-correlation:{id}] after")} else {"ordinary text".to_owned()}, "eventId":id})).boxed());
    }
    if function == "graphqlLimits" {
        return Some(
            (1u8..=12, 1u8..=10)
                .prop_map(
                    |(roots, depth)| json!({"roots":roots.to_string(),"depth":depth.to_string()}),
                )
                .boxed(),
        );
    }
    (function == "writeExclusive").then(|| {
        any::<bool>()
            .prop_map(|existing| json!({"existing":existing}))
            .boxed()
    })
}

pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "resolverFieldAdmission" => Some(8),
        "oauthDeniedSpec" | "bodyLimitTerminalSpec" => Some(1),
        "writeExclusive" => Some(2),
        "graphqlLimits" => Some(120),
        _ => None,
    }
}

pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.WrikeOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
