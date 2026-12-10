use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn stored(data: &[u8], cap: usize) -> Value {
    let len = data.len() as u16;
    let mut input = vec![1];
    input.extend(len.to_le_bytes());
    input.extend((!len).to_le_bytes());
    input.extend(data);
    json!({"input":input.iter().map(u8::to_string).collect::<Vec<_>>(), "cap":cap.to_string()})
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "decodeXmlEntities" => [
            "&lt;&#65;",
            "&lt;&gt;&quot;&apos;&amp;",
            "&#65;&#x41;",
            "&#0;",
            "&#1;",
            "&#xD800;",
            "&#xDFFF;",
            "&#x110000;",
            "unterminated &",
            "&external;",
        ]
        .into_iter()
        .map(|text| json!({"text":text}))
        .collect(),
        "zipRatioFixture" | "cellCapFixture" => vec![json!({"case":"fixed"})],
        "rtfDepthFixture" => vec![json!({"case":"fixed"})],
        "pdfToUnicode" => vec![json!({"case":"simple"})],
        "hostileParser" => [
            "zipCountLimit",
            "flateBomb",
            "malformedOctal",
            "oddToUnicode",
            "billionXml",
            "billionXmlDocxOdt",
            "zipTraversal",
            "zipOverlap",
            "zipBomb",
            "emptyZip",
            "zipCount",
            "cfbSingleSector",
            "cfbCycle",
            "cfbOutOfRange",
            "flateLimit",
            "xmlExternal",
        ]
        .into_iter()
        .map(|case| json!({"case":case}))
        .collect(),
        "pdfOctalEscape" => vec![json!({"digits":"101"}), json!({"digits":"040"})],
        "pdfHexByte" => vec![json!({"digits":"41"}), json!({"digits":"20"})],
        "inflateStored" => vec![
            stored(b"", 0),
            stored(b"abc", 3),
            stored(b"abc", 2),
            stored(b"abcd", 3),
        ],
        "pdfLiteralEscape" => ["n", "r", "t", "b", "f", "(", ")", "\\"]
            .into_iter()
            .map(|c| json!({"c":c}))
            .collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "decodeXmlEntities" => {
            Some(proptest::sample::select(boundaries("decodeXmlEntities")).boxed())
        }
        "zipRatioFixture" | "cellCapFixture" => Some(Just(json!({"case":"fixed"})).boxed()),
        "rtfDepthFixture" => Some(Just(json!({"case":"fixed"})).boxed()),
        "pdfToUnicode" => Some(Just(json!({"case":"simple"})).boxed()),
        "hostileParser" => Some(
            proptest::sample::select(vec![
                "zipCountLimit",
                "flateBomb",
                "malformedOctal",
                "oddToUnicode",
                "billionXml",
                "billionXmlDocxOdt",
                "zipTraversal",
                "zipOverlap",
                "zipBomb",
                "emptyZip",
                "zipCount",
                "cfbSingleSector",
                "cfbCycle",
                "cfbOutOfRange",
                "flateLimit",
                "xmlExternal",
            ])
            .prop_map(|case| json!({"case":case}))
            .boxed(),
        ),
        "pdfOctalEscape" => Some(
            (0u8..=127)
                .prop_map(|n| json!({"digits":format!("{n:03o}")}))
                .boxed(),
        ),
        "pdfHexByte" => Some(
            (0u8..=127)
                .prop_map(|n| json!({"digits":format!("{n:02X}")}))
                .boxed(),
        ),
        "inflateStored" => Some(
            (prop::collection::vec(any::<u8>(), 0..128), 0usize..130)
                .prop_map(|(data, cap)| stored(&data, cap))
                .boxed(),
        ),
        "pdfLiteralEscape" => Some(
            proptest::sample::select(vec!["n", "r", "t", "b", "f", "(", ")", "\\"])
                .prop_map(|c| json!({"c":c}))
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    match f {
        "zipRatioFixture" | "cellCapFixture" | "rtfDepthFixture" | "pdfToUnicode" => Some(1),
        "decodeXmlEntities" => Some(10),
        "hostileParser" => Some(16),
        "pdfLiteralEscape" => Some(8),
        "pdfOctalEscape" | "pdfHexByte" => Some(128),
        _ => None,
    }
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    match f {
        "decodeXmlEntities" | "zipRatioFixture" | "cellCapFixture" | "rtfDepthFixture"
        | "pdfToUnicode" | "hostileParser" | "pdfLiteralEscape" => Some(boundaries(f)),
        "pdfOctalEscape" => Some(
            (0u8..=127)
                .map(|n| json!({"digits":format!("{n:03o}")}))
                .collect(),
        ),
        "pdfHexByte" => Some(
            (0u8..=127)
                .map(|n| json!({"digits":format!("{n:02X}")}))
                .collect(),
        ),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Storage.AnydocParsers",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
