use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn input(field: &str, s: &str) -> Value {
    let bytes: Vec<String> = s.as_bytes().iter().map(u8::to_string).collect();
    json!({field: bytes})
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "verifyInboundPresigned" => [0,900,901].into_iter().flat_map(|future| [604800,604801].into_iter().map(move |ttl| json!({"futureSkew":format!("{future}"),"elapsed":"0","ttl":format!("{ttl}"),"regionOk":true,"payload":{"kind":"unsigned","fields":{}},"host":true,"canonical":true,"macOk":true}))).chain([0,1,604800,604801].into_iter().map(|elapsed| json!({"futureSkew":"0","elapsed":format!("{elapsed}"),"ttl":"604800","regionOk":true,"payload":{"kind":"unsigned","fields":{}},"host":true,"canonical":true,"macOk":true}))).collect(),
        "nextChunk" => [(0, None, 0, 0), (0, Some(0), 0, 0), (1, Some(2), 3, 2), (1, Some(2), 2, 2), (1, Some(2), 3, 1), (1, None, 3, 2), (1, Some(3), 4, 2)].into_iter().map(|(total,chunk,cap,max)| json!({"total":format!("{total}"),"chunk":chunk.map(|n| format!("{n}")),"maxObject":format!("{cap}"),"maxChunk":format!("{max}")})).collect(),
        "verifyInboundHeader" => [899,900,901].into_iter().flat_map(|skew| ["unsigned","sha256","streaming","other"].into_iter().flat_map(move |payload| [false,true].into_iter().map(move |mac| json!({"skew":format!("{skew}"),"regionOk":true,"payload":{"kind":payload,"fields":{}},"host":true,"date":true,"contentSha":true,"canonical":true,"macOk":mac})))).chain(["host","date","contentSha","canonical"].into_iter().map(|missing| { let mut v=json!({"skew":"0","regionOk":true,"payload":{"kind":"unsigned","fields":{}},"host":true,"date":true,"contentSha":true,"canonical":true,"macOk":true}); v[missing]=json!(false); v })).collect(),
        "validTimestampFields" => [(2024,2,29,23,59,59), (2023,2,29,0,0,0), (2000,2,29,0,0,0), (1900,2,29,0,0,0), (2024,0,1,0,0,0), (2024,12,31,24,0,0)].into_iter().map(|(year,month,day,hour,minute,second)| json!({"year":format!("{year}"),"month":format!("{month}"),"day":format!("{day}"),"hour":format!("{hour}"),"minute":format!("{minute}"),"second":format!("{second}")})).collect(),
        "validBucketName" => [
            "aa".into(),
            "aaa".into(),
            "a".repeat(63),
            "a".repeat(64),
            "192.168.0.1".into(),
            "xn--".into(),
        ]
        .iter()
        .map(|s| input("name", s))
        .collect(),
        "validObjectKey" => [
            "a/".repeat(511) + "aa",
            "a/".repeat(511) + "aaa",
            "..".into(),
            "\0".into(),
            "a/../b".into(),
            "<x>&".into(),
        ]
        .iter()
        .map(|s| input("key", s))
        .collect(),
        "validSimpleIdentifier" | "parsePrincipalId" | "parseVersionToken" | "parseEntityTag" => ["", "name", "\0"].iter().map(|s| input("s", s)).collect(),
        "mapError" => ["invalidArgument", "invalidBucketName", "invalidObjectKey", "noSuchBucket", "noSuchKey", "bucketAlreadyExists", "preconditionFailed", "notModified", "invalidRange", "entityTooLarge", "checksumMismatch", "accessDenied", "unavailable", "internal"].iter().map(|kind| json!({"kind":kind})).collect(),
        "validCredentialEntry" => [0, 15, 16, 17].into_iter().flat_map(|n| ["", "id"].into_iter().map(move |id| json!({"id":id.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>(),"secret":vec!["97";n]}))).collect(),
        "validListener" => [false,true].into_iter().flat_map(|p| [false,true].into_iter().flat_map(move |l| [false,true].into_iter().flat_map(move |c| [false,true].into_iter().map(move |k| json!({"plaintext":p,"loopback":l,"cert":c,"key":k}))))).collect(),
        "acceptChunk" => [(0,0,0,0),(0,1,1,1),(1,1,1,1),(1,2,3,1),(2,2,4,2)].into_iter().map(|(a,b,c,d)| json!({"total":a.to_string(),"chunk":b.to_string(),"maxObject":c.to_string(),"maxChunk":d.to_string()})).collect(),
        "authorize" => [false,true].into_iter().flat_map(|grant| ["private/x", "public"].into_iter().map(move |key| json!({"grants":if grant { vec![json!({"principal":"p","operation":"listObjectsV2","bucket":"bucket","keyPrefix":"private/"})] } else { vec![] },"principal":"p","operation":"listObjectsV2","bucket":"bucket","key":key}))).collect(),
        "decodePageToken" => {
            let actual = json!({"backend":"s3","principal":"p","operation":"list","bucket":"bucket","grantPrefix":"private/","requestedPrefix":"private/x","delimiter":"/"});
            let mut scopes = vec![actual.clone()];
            for (field, value) in [
                ("bucket", "other"),
                ("grantPrefix", "other/"),
                ("requestedPrefix", "private/other"),
                ("principal", "other"),
                ("operation", "get"),
            ] {
                let mut other = actual.clone();
                other[field] = json!(value);
                scopes.push(other);
            }
            let mut values = Vec::new();
            for expected in scopes { for now in [900,901] { for canonical in [false,true] { for mac in [false,true] {
                values.push(json!({"expected":expected,"actual":actual,"now":now.to_string(),"expiry":"900","canonical":canonical,"macOk":mac}));
            }}}} values
        },
        "sigv4Policy" => [899,900,901].into_iter().flat_map(|s| [604800,604801].into_iter().flat_map(move |ttl| ["unsigned","sha256","streaming","other"].into_iter().map(move |p| json!({"skew":s.to_string(),"ttl":ttl.to_string(),"regionOk":true,"payload":{"kind":p,"fields":{}}})))).collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "verifyInboundPresigned" => return Some((0u64..2000,0u64..700000,any::<bool>(),0usize..4,any::<bool>(),any::<bool>(),any::<bool>(),any::<bool>()).prop_map(|(time,ttl,region,payload,host,canonical,mac,future)| json!({"futureSkew":if future { time.to_string() } else { "0".into() },"elapsed":if future { "0".into() } else { time.to_string() },"ttl":ttl.to_string(),"regionOk":region,"payload":{"kind":(["unsigned","sha256","streaming","other"][payload]),"fields":{}},"host":host,"canonical":canonical,"macOk":mac})).boxed()),
        "nextChunk" => return Some((0u64..1000, proptest::option::of(0u64..1000), 0u64..1000, 0u64..1000).prop_map(|(total,chunk,extra,max_extra)| json!({"total":total.to_string(),"chunk":chunk.map(|n| n.to_string()),"maxObject":(total+extra).to_string(),"maxChunk":(total+max_extra).to_string()})).boxed()),
        "verifyInboundHeader" => return Some((0u64..2000, any::<bool>(), 0usize..4, any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(skew,region,payload,host,date,sha,canonical,mac)| json!({"skew":skew.to_string(),"regionOk":region,"payload":{"kind":(["unsigned","sha256","streaming","other"][payload]),"fields":{}},"host":host,"date":date,"contentSha":sha,"canonical":canonical,"macOk":mac})).boxed()),
        "validTimestampFields" => return Some((2000u64..2030, 1u64..13, 1u64..29, 0u64..24, 0u64..60, 0u64..60).prop_map(|(year,month,day,hour,minute,second)| json!({"year":year.to_string(),"month":month.to_string(),"day":day.to_string(),"hour":hour.to_string(),"minute":minute.to_string(),"second":second.to_string()})).boxed()),
        "validSimpleIdentifier" | "parsePrincipalId" | "parseVersionToken" | "parseEntityTag" => return Some("[a-z0-9]{0,30}".prop_map(|s| input("s", &s)).boxed()),
        "mapError" => return Some(proptest::sample::select(boundaries(f)).boxed()),
        "validCredentialEntry" => return Some(("[a-z]{0,20}", "[a-z]{0,30}").prop_map(|(id, secret)| json!({"id":id.bytes().map(|b|b.to_string()).collect::<Vec<_>>(),"secret":secret.bytes().map(|b|b.to_string()).collect::<Vec<_>>()})).boxed()),
        "validListener" => return Some(proptest::sample::select(boundaries(f)).boxed()),
        "acceptChunk" => return Some((0u64..1000, 0u64..1000, 0u64..1000, 0u64..1000).prop_map(|(total,chunk,object_extra,chunk_extra)| json!({"total":total.to_string(),"chunk":chunk.to_string(),"maxObject":(total + object_extra).to_string(),"maxChunk":(total + chunk_extra).to_string()})).boxed()),
        "authorize" => return Some((any::<bool>(), "[a-z]{0,20}", any::<bool>()).prop_map(|(grant,key,inside)| json!({"grants":if grant { vec![json!({"principal":"p","operation":"listObjectsV2","bucket":"bucket","keyPrefix":"private/"})] } else { vec![] },"principal":"p","operation":"listObjectsV2","bucket":"bucket","key":if inside { format!("private/{key}") } else {key}})).boxed()),
        "decodePageToken" => return Some((0u64..2000, 0u64..2000, 0usize..6, any::<bool>(), any::<bool>()).prop_map(|(now,expiry,scope,canonical,mac)| {let actual=json!({"backend":"s3","principal":"p","operation":"list","bucket":"bucket","grantPrefix":"private/","requestedPrefix":"private/x","delimiter":"/"}); let mut expected=actual.clone(); if scope > 0 { let (field, value) = [("bucket", "other"), ("grantPrefix", "other/"), ("requestedPrefix", "private/other"), ("principal", "other"), ("operation", "get")][scope - 1]; expected[field]=json!(value); } json!({"expected":expected,"actual":actual,"now":now.to_string(),"expiry":expiry.to_string(),"canonical":canonical,"macOk":mac})}).boxed()),
        "sigv4Policy" => return Some((0u64..1800, 0u64..700000, any::<bool>(), 0usize..4).prop_map(|(s,t,r,p)| json!({"skew":s.to_string(),"ttl":t.to_string(),"regionOk":r,"payload":{"kind":(["unsigned","sha256","streaming","other"][p]),"fields":{}}})).boxed()),
        _ => {}
    }
    let field = match f {
        "validBucketName" => "name",
        "validObjectKey" => "key",
        _ => return None,
    };
    Some(
        "[a-z0-9./_-]{0,80}"
            .prop_map(move |s| input(field, &s))
            .boxed(),
    )
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    match f {
        "validListener" => Some(16),
        "mapError" => Some(14),
        _ => None,
    }
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    matches!(f, "validListener" | "mapError").then(|| boundaries(f))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Storage.S3Gateway",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
