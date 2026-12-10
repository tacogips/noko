use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn boundaries(function: &str) -> Vec<Value> {
    if function == "bplistDataWithinBytes" {
        return vec![
            json!({"byteCount":0,"budget":0}),
            json!({"byteCount":4,"budget":4}),
            json!({"byteCount":4,"budget":3}),
            json!({"byteCount":14,"budget":0}),
        ];
    }
    if function == "mimeMultipartBody" {
        return ["", "hello", "hello\r\n\r\n", "hello\n", "hello\r"]
            .into_iter()
            .map(|body| json!({"body":body}))
            .collect();
    }
    if function == "filesystemPathText" {
        return [
            "/absolute/../escape",
            "/absolute/path",
            "../escape",
            "..",
            "a/../../escape",
            "a%2Fb",
            "%2e%2e%2fescape",
            "/tmp%2Fescape",
        ]
        .into_iter()
        .map(|path| json!({"darwin": false, "path": path}))
        .collect();
    }
    if function == "mimeAdjacentWords" {
        return vec![
            json!({"first":"A", "second":"B", "unknownCharset":false}),
            json!({"first":"A", "second":"B", "unknownCharset":true}),
            json!({"first":"Hello\r\nInjected:yes", "second":"B", "unknownCharset":false}),
        ];
    }
    if function == "mimeBody" {
        return [
            "X: y\n\nhello",
            "X: y\r\n\r\nhello",
            "X: y\n\n",
            "X: y\r\n\r\n",
            "X: y\n\nbody\r\n\r\nmore",
            "X: y",
        ]
        .into_iter()
        .map(|source| json!({"source":source}))
        .collect();
    }
    if function == "keyAccepts" {
        return vec![
            json!({"now":"10", "expiry":"10", "macOk":true, "formatOk":true}),
            json!({"now":"10", "expiry":"11", "macOk":true, "formatOk":true}),
            json!({"now":"10", "expiry":"11", "macOk":false, "formatOk":true}),
            json!({"now":"10", "expiry":"11", "macOk":true, "formatOk":false}),
        ];
    }
    if function == "percentDecodeAscii" {
        return [
            "", "hello", "%2F", "%2f", "%00", "%25", "%", "%2", "%ZZ", "%80", "café",
        ]
        .into_iter()
        .map(|source| json!({"source": source}))
        .collect();
    }
    if matches!(function, "defaultConfigPathText" | "defaultCachePathText") {
        return vec![
            json!({"home": "/home/user"}),
            json!({"home": "/"}),
            json!({"home": "/tmp/"}),
        ];
    }
    if function != "aliasesCompatible" {
        return vec![];
    }
    vec![
        json!({"primary": null, "legacy": null}),
        json!({"primary": "", "legacy": null}),
        json!({"primary": null, "legacy": "a"}),
        json!({"primary": "same", "legacy": "same"}),
        json!({"primary": "", "legacy": ""}),
        json!({"primary": "", "legacy": "a"}),
        json!({"primary": "a", "legacy": "b"}),
    ]
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "bplistDataWithinBytes" {
        return Some(
            (0_u8..=14, 0_u8..=16)
                .prop_map(|(byte_count, budget)| json!({"byteCount":byte_count,"budget":budget}))
                .boxed(),
        );
    }
    if function == "mimeMultipartBody" {
        return Some(
            (
                "[A-Za-z]{1,20}",
                proptest::sample::select(vec!["", "\r", "\n", "\r\n\r\n"]),
            )
                .prop_map(|(body, trailing)| json!({"body": format!("{body}{trailing}")}))
                .boxed(),
        );
    }
    if function == "filesystemPathText" {
        return Some(
            ("[a-z]{1,12}", any::<bool>())
                .prop_map(|(part, absolute)| {
                    let path = if absolute {
                        format!("/absolute/{part}")
                    } else {
                        format!("../{part}")
                    };
                    json!({"darwin": false, "path": path})
                })
                .boxed(),
        );
    }
    if function == "mimeAdjacentWords" {
        return Some(("[A-Za-z]{1,12}", "[A-Za-z]{1,12}", any::<bool>()).prop_map(|(first, second, unknown)| json!({"first": first, "second": second, "unknownCharset":unknown})).boxed());
    }
    if function == "mimeBody" {
        return Some(
            ("[A-Za-z0-9]{1,30}", any::<bool>())
                .prop_map(|(body, crlf)| {
                    let delimiter = if crlf { "\r\n\r\n" } else { "\n\n" };
                    json!({"source": format!("X: y{delimiter}{body}")})
                })
                .boxed(),
        );
    }
    if function == "keyAccepts" {
        return Some((any::<i64>(), any::<i64>(), any::<bool>(), any::<bool>()).prop_map(|(now, expiry, mac_ok, format_ok)| json!({"now":now.to_string(), "expiry":expiry.to_string(), "macOk":mac_ok, "formatOk":format_ok})).boxed());
    }
    if function == "percentDecodeAscii" {
        return Some(
            "[a-zA-Z0-9%]{0,40}"
                .prop_map(|source| json!({"source": source}))
                .boxed(),
        );
    }
    if matches!(function, "defaultConfigPathText" | "defaultCachePathText") {
        return Some(
            "[a-z]{1,16}"
                .prop_map(|name| json!({"home": format!("/home/{name}")}))
                .boxed(),
        );
    }
    (function == "aliasesCompatible").then(|| {
        (
            proptest::option::of(".{0,32}"),
            proptest::option::of(".{0,32}"),
        )
            .prop_map(|(primary, legacy)| json!({"primary": primary, "legacy": legacy}))
            .boxed()
    })
}
fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Apple.Parsers",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
