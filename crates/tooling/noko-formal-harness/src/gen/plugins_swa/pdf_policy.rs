//! Deterministic inputs for the PDF policy model.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const ERRORS: &[&str] = &[
    "usage",
    "policyDenied",
    "tierDenied",
    "outputExists",
    "pathEscape",
    "invalidPdf",
    "unsupported",
    "limitExceeded",
    "timeout",
    "passwordRequired",
    "wrongPassword",
    "io",
    "libraryPanic",
    "workerFailed",
    "internal",
];
const OPS: &[&str] = &[
    "info",
    "outline",
    "text",
    "pages",
    "attachments",
    "images",
    "extractAttachments",
    "extractImages",
    "validate",
    "merge",
    "split",
    "extractPages",
    "deletePages",
    "reorder",
    "rotate",
    "setMetadata",
    "optimize",
    "decrypt",
    "encrypt",
    "workflowRead",
    "workflowWrite",
];
const LIMITS: &[(&str, u64)] = &[
    ("maxInputBytes", 1 << 30),
    ("maxObjects", 5_000_000),
    ("maxPages", 100_000),
    ("maxStreamBytes", 1 << 30),
    ("maxTotalDecompressedBytes", 4 << 30),
    ("maxOutputBytes", 4 << 30),
    ("maxTextBytes", 16 << 20),
    ("maxExtractedFiles", 1000),
    ("maxMergeInputs", 64),
    ("timeoutMs", 600_000),
];
fn tag(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "kindName" | "exitCode" => ERRORS.iter().map(|k|json!({"k":tag(k)})).collect(),
        "isWrite" => OPS.iter().map(|op|json!({"op":tag(op)})).collect(),
        "admit" => OPS.iter().flat_map(|op| ["reader", "full"].into_iter().flat_map(move |tier| [false,true].into_iter().map(move |pm|json!({"op":tag(op),"tier":tag(tier),"pluginMode":pm})))).collect(),
        "validPdfLimits" => LIMITS.iter().flat_map(|(key,cap)| [0,1,*cap,*cap+1].into_iter().map(move |n| { let mut l = serde_json::Map::new(); for (k,_) in LIMITS { l.insert((*k).into(), json!(if k == key {n} else {1}.to_string())); } json!({"l":l}) })).collect(),
        "decideOutput" => (0..64).map(|n|json!({"r":{"inPlace":n&1!=0,"inPlaceFlag":n&2!=0,"targetExists":n&4!=0,"force":n&8!=0,"sameAsInput":n&16!=0,"pluginMode":n&32!=0}})).collect(),
        "parsePageSelection" => ["", "1", "0", "1-", "3-1", "1-3,2-4,1", "1-3,1-3", "4294967296", "1-4294967296", "1--2", " 1", "1,", "2-2"].iter().flat_map(|s| [0,1,4].into_iter().map(move |n| json!({"spec":s,"pageCount":n.to_string()}))).collect(),
        "sanitizeEmbeddedName" => ["", "../a.pdf", "a\\b", "..", " .x. ", "foo\u{0}bar\u{7f}:x", "é.pdf", &"x".repeat(130), &".".repeat(130)].iter().flat_map(|s| [0,1,999].into_iter().map(move |n|json!({"raw":s,"index":n.to_string()}))).collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "validPdfLimits" => Some(
            proptest::collection::vec(0u64..=5_000_000_000, LIMITS.len())
                .prop_map(|values| {
                    let l: serde_json::Map<String, Value> = LIMITS
                        .iter()
                        .zip(values)
                        .map(|((key, _), n)| ((*key).into(), json!(n.to_string())))
                        .collect();
                    json!({"l": l})
                })
                .boxed(),
        ),
        "parsePageSelection" => Some(
            ("[0-9, -]{0,30}", 0u32..30)
                .prop_map(|(spec, count)| json!({"spec": spec, "pageCount": count.to_string()}))
                .boxed(),
        ),
        "sanitizeEmbeddedName" => Some(
            ("[a-zA-Z0-9./ :]{0,160}", 0u32..10000)
                .prop_map(|(raw, index)| json!({"raw":raw,"index":index.to_string()}))
                .boxed(),
        ),
        _ => {
            let cases = boundaries(f);
            if cases.is_empty() {
                None
            } else {
                Some(proptest::sample::select(cases).boxed())
            }
        }
    }
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    exhaustive_domain(f).map(|values| values.len())
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    match f {
        "kindName" | "exitCode" | "isWrite" | "admit" | "decideOutput" => Some(boundaries(f)),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.PdfPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
