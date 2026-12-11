use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
pub fn boundaries(f: &str) -> Vec<Value> {
    if f == "encodeListObjectsXml" || f == "roundtripListObjectsV2" {
        return vec![
            json!({"keys":[],"prefixes":[],"token":null,"truncated":false}),
            json!({"keys":["", "<script>&\"'"],"prefixes":["", "a/"],"token":"","truncated":true}),
            json!({"keys":["key"],"prefixes":["private/"],"token":"token","truncated":true}),
        ];
    }
    if f == "encodeError" {
        return [
            ("", ""),
            ("Not Found", "missing"),
            ("<code>", "<script>&\"'"),
        ]
        .into_iter()
        .map(|(code, message)| json!({"code":code,"message":message}))
        .collect();
    }
    if f == "resolveTargetRaw" {
        return boundaries("routeRaw")
            .into_iter()
            .map(|mut v| {
                if let Some(o) = v.as_object_mut() {
                    o.remove("method");
                    o.remove("listV2");
                }
                v
            })
            .collect();
    }
    if f == "routeRaw" {
        return [("s3.example", "/", "GET", false), ("s3.example", "/bucket/key", "GET", false), ("bucket.s3.example", "/other/key", "GET", false), ("s3.example", "/bucket/%2e%2e%2fsecret", "GET", false), ("s3.example", "/bucket", "GET", true), ("s3.example", "bucket/key", "GET", false)].iter().map(|(host,path,method,list)| json!({"host":host,"path":path,"suffixes":["s3.example"],"method":method,"listV2":list})).collect();
    }
    if f == "escapeXmlText" || f == "unescapeNamedXmlText" {
        return [
            "",
            "plain",
            "<script>&\"'",
            "&amp;&lt;&gt;&quot;&apos;",
            "&bad;",
        ]
        .iter()
        .map(|s| json!({"s":s}))
        .collect();
    }
    if f == "percentDecodeUtf8" {
        return ["", "%", "%FF", "%C3%A9", "%C3%28", "%2e%2e%2f", "%GG"]
            .iter()
            .map(|s| json!({"bytes":s.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>()}))
            .collect();
    }
    if f == "percentDecodeRaw" {
        return ["", "abc", "%", "%2", "%GG", "%2e%2e%2f", "a%2Fb"]
            .iter()
            .map(|s| json!({"bytes":s.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>()}))
            .collect();
    }
    if f != "routeRequest" {
        return vec![];
    }
    ["GET", "HEAD", "PUT", "DELETE", "POST"].iter().flat_map(|method| [false, true].into_iter().flat_map(move |bucket| [false, true].into_iter().flat_map(move |key| [false, true].into_iter().map(move |list| json!({"method":method,"hasBucket":bucket,"hasKey":key,"listV2":list}))))).collect()
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "encodeListObjectsXml" | "roundtripListObjectsV2" => Some((proptest::collection::vec("[a-zA-Z0-9<&;\"']{0,20}",0..4), proptest::collection::vec("[a-zA-Z0-9/<&]{0,20}",0..4), proptest::option::of("[a-zA-Z0-9]{0,20}"),any::<bool>()).prop_map(|(keys,prefixes,token,truncated)| json!({"keys":keys,"prefixes":prefixes,"token":token,"truncated":truncated})).boxed()),
        "encodeError" => Some(("[a-zA-Z0-9<&;\"']{0,40}", "[a-zA-Z0-9<&;\"']{0,40}").prop_map(|(code,message)| json!({"code":code,"message":message})).boxed()),
        "resolveTargetRaw" => Some(("[a-z]{3,12}", "[a-z]{1,20}", any::<bool>()).prop_map(|(bucket,key,virtual_host)| json!({"host":if virtual_host {format!("{bucket}.s3.example")} else {"s3.example".to_owned()},"path":if virtual_host {format!("/{key}")} else {format!("/{bucket}/{key}")},"suffixes":["s3.example"]})).boxed()),
        "routeRaw" => Some(("[a-z]{3,12}", "[a-z]{1,20}", any::<bool>(), any::<bool>()).prop_map(|(bucket,key,virtual_host,list)| json!({"host":if virtual_host {format!("{bucket}.s3.example")} else {"s3.example".to_owned()},"path":if virtual_host {format!("/{key}")} else {format!("/{bucket}/{key}")},"suffixes":["s3.example"],"method":"GET","listV2":list})).boxed()),
        "escapeXmlText" | "unescapeNamedXmlText" => Some("[a-zA-Z0-9<&;\"']{0,40}".prop_map(|s|json!({"s":s})).boxed()),
        "percentDecodeUtf8" => Some(("[a-zA-Z0-9]{0,30}", prop::sample::select(vec!["", "%", "%GG", "%FF", "%C3%A9", "%C3%28", "%2F"])).prop_map(|(s,suffix)|json!({"bytes":format!("{s}{suffix}").bytes().map(|b|b.to_string()).collect::<Vec<_>>()})).boxed()),
        "percentDecodeRaw" => Some(("[a-zA-Z0-9]{0,30}", prop::sample::select(vec!["", "%", "%2", "%GG", "%2F", "%2e"])) .prop_map(|(s, suffix)|json!({"bytes":format!("{s}{suffix}").bytes().map(|b|b.to_string()).collect::<Vec<_>>()})).boxed()),
        "routeRequest" => Some((prop_oneof![prop::sample::select(vec!["GET".to_owned(), "HEAD".to_owned(), "PUT".to_owned(), "DELETE".to_owned(), "POST".to_owned()]), "[A-Z]{1,12}"], any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(method,bucket,key,list)|json!({"method":method,"hasBucket":bucket,"hasKey":key,"listV2":list})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Storage.S3Protocol",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
