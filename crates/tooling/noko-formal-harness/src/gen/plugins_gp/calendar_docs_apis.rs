//! Page-limit boundary and seeded inputs.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "docCommands" || function == "docScope" {
        return ["docs", "sheets", "drive"]
            .into_iter()
            .flat_map(|product| {
                ["reader", "writer"]
                    .into_iter()
                    .map(move |role| json!({"product":product,"role":role}))
            })
            .collect();
    }
    if function == "exhaustedProviderFailureSpec" {
        return [false, true]
            .into_iter()
            .map(|not_dispatched| json!({"notDispatched":not_dispatched}))
            .collect();
    }
    if function == "calendarEndpointSegment" {
        return [
            "",
            ".",
            "..",
            "primary",
            "a/b",
            "calendar/id",
            "a?b",
            "a#b",
            "a b",
            "a%b",
        ]
        .into_iter()
        .map(|calendar| json!({"calendar": calendar}))
        .collect();
    }
    if function == "authorizeCommand" {
        use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
        let mut cases = Vec::new();
        for product in [DocProduct::Docs, DocProduct::Sheets, DocProduct::Drive] {
            for role in [DocRole::Reader, DocRole::Writer] {
                let commands = catalog::commands(product, role);
                for command in commands.iter().copied().chain([
                    "unknown",
                    "document delete",
                    "files delete",
                    "--help",
                ]) {
                    cases.push(json!({"catalog":commands,"command":command}));
                }
            }
        }
        cases.sort_by_cached_key(Value::to_string);
        cases.dedup();
        return cases;
    }
    if function == "calendarBaseSpec" {
        let mut cases = Vec::new();
        for scheme in ["https", "http"] {
            for host in ["www.googleapis.com", "googleapis.com.evil", "127.0.0.1", ""] {
                for clean in [false, true] {
                    cases.push(json!({"scheme":scheme,"host":host,"loopback":host == "127.0.0.1","hasHost":!host.is_empty(),"clean":clean}));
                }
            }
        }
        return cases;
    }
    if function == "freeBusySpec" {
        let mut cases = Vec::new();
        for finish in [0_u64, 1, 86400, 86401, 31536000] {
            for maximum in [0_u64, 1, 86400, 31536000] {
                for items in [0_u64, 1, 50, 51] {
                    cases.push(json!({"start":"0","finish":finish.to_string(),"items":items.to_string(),"maximum":maximum.to_string(),"itemsValid":true,"optionsValid":true}));
                }
            }
        }
        cases.push(json!({"start":"0","finish":"11","items":"1","maximum":"10","itemsValid":true,"optionsValid":true}));
        return cases;
    }
    if function == "calendarBaseAccepted" {
        return ["https", "http", "ftp"].into_iter().flat_map(|scheme| [false,true].into_iter().flat_map(move |loopback| [false,true].into_iter().flat_map(move |has_host| [false,true].into_iter().map(move |clean| json!({"scheme":scheme,"loopback":loopback,"hasHost":has_host,"clean":clean}))))).collect();
    }
    if function == "uploadSessionAccepted" {
        return ["https", "http"]
            .into_iter()
            .flat_map(|scheme| {
                [
                    "www.googleapis.com",
                    "upload.googleapis.com",
                    "googleapis.com.evil",
                    "xn--e1afmkfd.xn--p1ai",
                ]
                .into_iter()
                .flat_map(move |host| {
                    [false, true]
                        .into_iter()
                        .map(move |clean| json!({"scheme":scheme,"host":host,"clean":clean}))
                })
            })
            .collect();
    }
    if function == "freeBusyAccepted" {
        return [0_u64, 1, 50, 51].into_iter().flat_map(|items| [false,true].into_iter().flat_map(move |valid| [0_u64, 1, 86400, 31536000].into_iter().map(move |finish| json!({"start":"0","finish":finish.to_string(),"items":items.to_string(),"itemsValid":valid,"optionsValid":true})))).collect();
    }
    if function == "readerRejectsMutation" {
        [
            vec![],
            vec!["calendars"],
            vec!["delete", "calendar", "event"],
            vec!["create", "calendar", "{}"],
            vec!["update", "calendar", "event", "{}"],
            vec!["create", "calendar", "invalid-json"],
            vec!["update"],
            vec!["delete", "calendar/id", "event"],
            vec!["unknown"],
        ]
        .into_iter()
        .map(|args| json!({"args": args}))
        .collect()
    } else if function == "inlineLimits" {
        [0_u64, 1, 63, 64, 65, 255, 256, 257, 1_048_575, 1_048_576, 67_108_864, 67_108_865]
            .into_iter()
            .map(|n| json!({"concurrency":n.to_string(),"queue":n.to_string(),"responseBytes":n.to_string()}))
            .collect()
    } else if function == "ioCause" {
        [
            "connectionRefused",
            "networkUnreachable",
            "timedOut",
            "interrupted",
            "connectionReset",
            "connectionAborted",
            "other",
            "nonIo",
        ]
        .into_iter()
        .map(|kind| json!({"kind":kind}))
        .collect()
    } else if function == "defaultPageLimit" {
        vec![json!({})]
    } else if function == "nextOffset" {
        [
            None,
            Some("bytes=0-0"),
            Some("bytes=0-4"),
            Some("bytes=0-9"),
            Some("bytes=0-10"),
            Some("bytes=0-999"),
            Some("bytes=1-4"),
            Some("bad"),
        ]
        .into_iter()
        .flat_map(|range| {
            [0_u64, 1, 5, 10, 11]
                .into_iter()
                .map(move |offset| json!({"range":range,"offset":offset.to_string(),"total":"10"}))
        })
        .collect()
    } else if function == "pageLimit" {
        [0_u64, 1, 9, 10, 11, 99, 100, 101, 255, 256, u64::MAX]
            .into_iter()
            .map(|n| json!({"n": n.to_string()}))
            .collect()
    } else {
        vec![]
    }
}

pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "exhaustedProviderFailureSpec" {
        return Some(
            any::<bool>()
                .prop_map(|v| json!({"notDispatched":v}))
                .boxed(),
        );
    }
    if function == "docCommands" || function == "docScope" || function == "calendarEndpointSegment"
    {
        return Some(proptest::sample::select(boundaries(function)).boxed());
    }
    if matches!(
        function,
        "calendarBaseSpec"
            | "freeBusySpec"
            | "calendarBaseAccepted"
            | "uploadSessionAccepted"
            | "freeBusyAccepted"
            | "authorizeCommand"
    ) {
        return Some(proptest::sample::select(boundaries(function)).boxed());
    }
    if function == "readerRejectsMutation" {
        return Some(
            (
                proptest::sample::select(vec![
                    "create",
                    "update",
                    "delete",
                    "calendars",
                    "unknown",
                ]),
                proptest::collection::vec(
                    proptest::sample::select(vec![
                        "calendar",
                        "calendar/id",
                        "event",
                        "{}",
                        "invalid-json",
                        "",
                    ]),
                    0..6,
                ),
            )
                .prop_map(|(command, rest)| {
                    let mut args = vec![command];
                    args.extend(rest);
                    json!({"args": args})
                })
                .boxed(),
        );
    }
    if function == "inlineLimits" {
        return Some(
            (0_u32..1000, 0_u32..1000, 0_u32..70_000_000)
                .prop_map(|(concurrency, queue, response_bytes)| {
                    json!({
                        "concurrency":concurrency.to_string(),
                        "queue":queue.to_string(),
                        "responseBytes":response_bytes.to_string()
                    })
                })
                .boxed(),
        );
    }
    if function == "ioCause" {
        return Some(proptest::sample::select(boundaries(function)).boxed());
    }
    if function == "defaultPageLimit" {
        return Some(Just(json!({})).boxed());
    }
    if function == "nextOffset" {
        return Some(
            (0u32..10000, 0u32..10000, 0u8..4)
                .prop_map(|(total, offset, kind)| {
                    let range = match kind {
                        0 => None,
                        1 => Some(format!("bytes=0-{}", total.saturating_sub(1))),
                        2 => Some(format!("bytes=0-{offset}")),
                        _ => Some("invalid".to_owned()),
                    };
                    json!({"range":range,"offset":offset.to_string(),"total":total.to_string()})
                })
                .boxed(),
        );
    }
    (function == "pageLimit").then(|| {
        (0_u64..=512)
            .prop_map(|n| json!({"n": n.to_string()}))
            .boxed()
    })
}

pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "docCommands" | "docScope" => Some(6),
        "exhaustedProviderFailureSpec" => Some(2),
        "calendarEndpointSegment" => Some(boundaries(function).len()),
        "calendarBaseSpec"
        | "freeBusySpec"
        | "calendarBaseAccepted"
        | "uploadSessionAccepted"
        | "freeBusyAccepted"
        | "authorizeCommand" => Some(boundaries(function).len()),
        "defaultPageLimit" => Some(1),
        "ioCause" => Some(8),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.CalendarDocsApis",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
