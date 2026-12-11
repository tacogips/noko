use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(f: &str) -> Vec<Value> {
    let tags = [None, Some("a"), Some("b"), Some("*")];
    match f {
        "conditions" => tags
            .into_iter()
            .flat_map(|etag| {
                tags.into_iter().flat_map(move |m| {
                    tags.into_iter()
                        .map(move |n| json!({"etag":etag,"ifMatch":m,"ifNoneMatch":n}))
                })
            })
            .collect(),
        "upstreamConditions" => tags
            .into_iter()
            .flat_map(|m| {
                tags.into_iter()
                    .map(move |n| json!({"ifMatch":m,"ifNoneMatch":n}))
            })
            .collect(),
        "validRawKey" | "smbPathAccepted" => ["", "ok", "a/b", "../escape", ".s3-gateway-test.tmp", "a/.s3-gateway-objects", "a//b", "a/./b", "a/../b", "\\\\server\\share"].into_iter().map(|key| json!({"key":key.bytes().map(|b| b.to_string()).collect::<Vec<_>>()})).collect(),
        "recoveryAdmitted" => [(0,0),(1,0),(1,1),(2,1),(2,2)].into_iter().map(|(pending,remaining)| json!({"pending":pending.to_string(),"remaining":remaining.to_string()})).collect(),
        "commitReplay" => [
            "none",
            "afterStagingWrite",
            "afterCommitRecord",
            "afterPublishBeforeCleanup",
        ]
        .iter()
        .flat_map(|point| {
            [None, Some("old")]
                .iter()
                .map(move |old| json!({"old":old,"new":"new","crash":point}))
        })
        .collect(),
        "listObjects" => vec![
            json!({"keys":[],"prefix":"","delimiter":null,"continuation":null,"maxKeys":"1"}),
            json!({"keys":["a","b","dir/item"],"prefix":"","delimiter":"/","continuation":null,"maxKeys":"1"}),
            json!({"keys":["a","b"],"prefix":"","delimiter":null,"continuation":"b","maxKeys":"1000"}),
            json!({"keys":["a-b"],"prefix":"","delimiter":"-","continuation":null,"maxKeys":"1000"}),
            json!({"keys":["a-","a-b"],"prefix":"","delimiter":"-","continuation":null,"maxKeys":"1000"}),
            json!({"keys":(0..1001).map(|n| format!("key{n:04}")).collect::<Vec<_>>(),"prefix":"","delimiter":null,"continuation":null,"maxKeys":"1000"}),
        ],
        "writeConditionsStarExisting" => vec![json!({})],
        "smbTransportAvailable" => vec![json!({})],
        "sequenceReplay" => vec![json!({"operations":[]}), json!({"operations":[{"key":"a","data":"old","crash":"none"},{"key":"a","data":"partial","crash":"afterCommitRecord"},{"key":"b","data":"new","crash":"afterPublishBeforeCleanup"},{"key":"a","data":"final","crash":"none"}]})],
        "symlinkRejected" => vec![json!({})],
        "deepRecovery" => [0, 1, 16, 32].into_iter().map(|depth| json!({"depth":depth.to_string()})).collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    let tag = || {
        prop::option::of(prop_oneof![
            Just("*".to_owned()),
            "[a-z0-9]{1,20}".prop_map(|s| s)
        ])
    };
    match f {
        "conditions" => Some(
            (tag(), tag(), tag())
                .prop_map(|(etag, m, n)| json!({"etag":etag,"ifMatch":m,"ifNoneMatch":n}))
                .boxed(),
        ),
        "upstreamConditions" => Some(
            (tag(), tag())
                .prop_map(|(m, n)| json!({"ifMatch":m,"ifNoneMatch":n}))
                .boxed(),
        ),
        "validRawKey" | "smbPathAccepted" => Some("[a-zA-Z0-9._/-]{0,30}".prop_map(|key| json!({"key":key.bytes().map(|b| b.to_string()).collect::<Vec<_>>()})).boxed()),
        "recoveryAdmitted" => Some((0u64..20, 0u64..20).prop_map(|(pending,remaining)| json!({"pending":pending.to_string(),"remaining":remaining.to_string()})).boxed()),
        "commitReplay" => Some((prop::option::of("[a-z]{0,12}"), "[a-z]{0,12}", prop::sample::select(vec!["none", "afterStagingWrite", "afterCommitRecord", "afterPublishBeforeCleanup"])).prop_map(|(old,new,crash)| json!({"old":old,"new":new,"crash":crash})).boxed()),
        "listObjects" => Some((proptest::collection::btree_set("[a-z-]{2,5}(/[a-z-]{2,5})?", 0..12).prop_filter("keys cannot be both files and directories", |keys| !keys.iter().any(|key| keys.iter().any(|other| other.strip_prefix(key.as_str()).is_some_and(|suffix| suffix.starts_with('/'))))), prop::sample::select(vec!["", "a", "b"]), prop::option::of(prop::sample::select(vec!["-", "/"])), prop::option::of("[a-z-]{1,8}"), 1usize..6).prop_map(|(keys,prefix,delimiter,continuation,max)| json!({"keys":keys.into_iter().collect::<Vec<_>>(),"prefix":prefix,"delimiter":delimiter,"continuation":continuation,"maxKeys":max.to_string()})).boxed()),
        "smbTransportAvailable" => Some(Just(json!({})).boxed()),
        "writeConditionsStarExisting" => Some(Just(json!({})).boxed()),
        "sequenceReplay" => Some(proptest::collection::vec((prop::sample::select(vec!["a", "b", "c"]), "[a-z]{0,12}", prop::sample::select(vec!["none", "afterStagingWrite", "afterCommitRecord", "afterPublishBeforeCleanup"])), 0..8).prop_map(|ops| json!({"operations":ops.into_iter().map(|(key,data,crash)| json!({"key":key,"data":data,"crash":crash})).collect::<Vec<_>>()})).boxed()),
        "symlinkRejected" => Some(Just(json!({})).boxed()),
        "deepRecovery" => Some((0u64..=32).prop_map(|depth| json!({"depth":depth.to_string()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    exhaustive_domain(f).map(|domain| domain.len())
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    match f {
        "symlinkRejected" | "smbTransportAvailable" | "writeConditionsStarExisting" => {
            Some(vec![json!({})])
        }
        "deepRecovery" => Some(
            (0u64..=32)
                .map(|depth| json!({"depth":depth.to_string()}))
                .collect(),
        ),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Storage.S3Backend",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
