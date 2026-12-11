//! Boundary and randomized inputs for CLI request limits.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "rootLeafAccepted" => vec![
            json!({"absolute":false,"components":["safe.pdf"],"symlinks":[]}),
            json!({"absolute":false,"components":["safe","nested","out.pdf"],"symlinks":[]}),
            json!({"absolute":false,"components":["..","out.pdf"],"symlinks":[]}),
            json!({"absolute":true,"components":["out.pdf"],"symlinks":[]}),
            json!({"absolute":false,"components":["link","out.pdf"],"symlinks":["link"]}),
            json!({"absolute":false,"components":["bad\u{0}name"],"symlinks":[]}),
        ],
        "parseWorkflowRequest" => {
            let req = |version: Value, env: Value, config: Value, inputs: Value, variables: Value, role: &str| json!({"versionPresent":!version.is_null(),"envPresent":!env.is_null(),"version":version,"env":env,"config":config,"inputs":inputs,"variables":variables,"topConfig":null,"topInputs":null,"topVariables":null,"role":role});
            let valid = json!({"operation":"validate"});
            let mut null_version = req(Value::Null, Value::Null, Value::Null, valid.clone(), Value::Null, "full");
            null_version["versionPresent"] = json!(true);
            let mut null_env = req(Value::Null, Value::Null, Value::Null, valid.clone(), Value::Null, "full");
            null_env["envPresent"] = json!(true);
            vec![
                req(Value::Null, Value::Null, Value::Null, valid.clone(), Value::Null, "full"),
                null_version,
                null_env,
                req(json!("2"), Value::Null, Value::Null, valid.clone(), Value::Null, "full"),
                req(json!("1"), json!({"x":"y"}), Value::Null, valid.clone(), Value::Null, "full"),
                req(Value::Null, json!({}), json!({"nested":[{"workerPath":"bad"}]}), valid.clone(), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"validate","nested":{"WorkerPath":"case"}}), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"rotate","inPlace":true}), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"rotate"}), Value::Null, "reader"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":""}), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"validate","output":"../escape"}), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"validate","output":"/absolute"}), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"validate","output":"link/out"}), Value::Null, "full"),
                req(Value::Null, Value::Null, Value::Null, json!({"operation":"validate","output":"bad\u{0}name"}), Value::Null, "full"),
            ]
        },
        "validateStructure" => [(0,0,true),(130,0,false),(0,300,false),(0,0,false),(0,1,false),(0,255,false),(0,256,false)].into_iter().map(|(depth,repeats,cycle)| json!({"depth":depth.to_string(),"repeats":repeats.to_string(),"cycle":cycle})).collect(),
        "capFindings" => vec![json!({"findings":[]}), json!({"findings": vec!["x"; 300]})],
        "writeManyOutcome" => vec![json!({"before":[],"published":["out.bin"],"remaining":[],"publicationSucceeded":true,"rollbackSucceeded":true}), json!({"before":["out.bin"],"published":["out.bin"],"remaining":["out.bin"],"publicationSucceeded":false,"rollbackSucceeded":true})],
        "forbiddenOverrideKey" => ["binaryPath", "workerPath", "worker", "NOKO_PLUGIN_ID", "pdfBin", "WorkerPath", "", "other"].into_iter().map(|key| json!({"key":key})).collect(),
        "redactAddonKeys" => vec![json!({"keys":[]}), json!({"keys":["password", "userPassword", "ownerPassword", "Password", "keep"]})],
        "workerRequestCap" => [0,1,3,4,128 * 1024 * 1024,u64::MAX].into_iter().flat_map(|size| [0,1,64,u64::MAX].into_iter().map(move |count| json!({"maxInputBytes":size.to_string(),"maxMergeInputs":count.to_string()}))).collect(),
        "workflowRequestCap" => [0,1,128 * 1024 * 1024,u64::MAX].into_iter().map(|size: u64| json!({"maxInputBytes":size.to_string()})).collect(),
        "workerErrorKind" => ["usage", "policyDenied", "tierDenied", "outputExists", "pathEscape", "invalidPdf", "unsupported", "limitExceeded", "timeout", "passwordRequired", "wrongPassword", "io", "libraryPanic", "workerFailed", "internal", "WorkerFailed", ""].into_iter().map(|kind| json!({"kind":kind})).collect(),
        "workerEncode" => vec![json!({"bytes": []}), json!({"bytes": [0]}), json!({"bytes": [255, 0]}), json!({"bytes": [0, 127, 255]}), json!({"bytes": [1, 2, 3, 4]})],
        "workerDecode" => ["", "AA==", "AQID", "A", "AB==", "AA=A", "AAA=AAAA", "!!!!"].into_iter().map(|encoded| json!({"encoded": encoded})).chain(std::iter::once(json!({"encoded": "A".repeat(1024 * 1024 + 1)}))).collect(),
        "redactPasswords" => vec![json!({"value": {"password": "secret", "nested": [{"ownerPassword": "secret", "other": 1}, {"userPassword": "secret"}]}}), json!({"value": {"Password": "mixed-case", "password": null}}), json!({"value": [1, true, null]})],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "parseWorkflowRequest" => Some(("[a-zA-Z0-9]{1,20}", any::<bool>(), any::<bool>(), 0u8..5).prop_map(|(name, in_place, reader, mode)| {
            let inputs = match mode {
                0 => json!({"operation":"validate", "output": name, "inPlace":in_place}),
                1 => json!({"operation":"rotate", "inPlace":in_place}),
                2 => json!({"operation":"validate", "nested":{"workerPath":name}}),
                3 => json!({"operation":"validate", "nested":{"WorkerPath":name}}),
                _ => json!({"operation":name}),
            };
            json!({"version":null,"env":null,"versionPresent":false,"envPresent":false,"config":null,"inputs":inputs,"variables":null,"topConfig":null,"topInputs":null,"topVariables":null,"role":if reader {"reader"} else {"full"}})
        }).boxed()),
        "rootLeafAccepted" => Some(("[a-zA-Z0-9]{1,20}", "[a-zA-Z0-9]{1,20}", any::<bool>()).prop_map(|(dir, leaf, absolute)| json!({"absolute":absolute,"components":[dir,leaf],"symlinks":[]})).boxed()),
        "validateStructure" => Some(prop_oneof![
            (0u16..=300).prop_map(|repeats| json!({"depth":"0","repeats":repeats.to_string(),"cycle":false})),
            Just(json!({"depth":"130","repeats":"0","cycle":false})),
        ].boxed()),
        "forbiddenOverrideKey" => Some("[a-zA-Z]{1,16}".prop_map(|key| json!({"key":key})).boxed()),
        "redactAddonKeys" => Some(proptest::collection::btree_set("[a-zA-Z]{1,12}", 0..8).prop_map(|keys| json!({"keys":keys.into_iter().collect::<Vec<_>>() })).boxed()),
        "workerRequestCap" => Some((any::<u64>(),any::<u64>()).prop_map(|(size,count)| json!({"maxInputBytes":size.to_string(),"maxMergeInputs":count.to_string()})).boxed()),
        "workflowRequestCap" => Some(any::<u64>().prop_map(|size| json!({"maxInputBytes":size.to_string()})).boxed()),
        "workerErrorKind" => Some("[a-zA-Z]{1,20}".prop_map(|kind| json!({"kind":kind})).boxed()),
        "workerEncode" => Some(proptest::collection::vec(any::<u8>(), 0..128).prop_map(|bytes| json!({"bytes": bytes})).boxed()),
        "workerDecode" => Some(proptest::collection::vec(any::<u8>(), 0..128).prop_map(|bytes| json!({"encoded": noko_plugin_pdf_cli::formal_hooks::encode(&bytes)})).boxed()),
        "redactPasswords" => Some("[a-zA-Z0-9]{0,30}".prop_map(|password| json!({"value": {"password": password, "child": [{"userPassword": "secret"}, {"keep": 1}]}})).boxed()),
        _ => {
            let values = boundaries(function);
            if values.is_empty() { None } else { Some(proptest::sample::select(values).boxed()) }
        }
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "writeManyOutcome").then_some(2)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Pdf.ReadCli",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
