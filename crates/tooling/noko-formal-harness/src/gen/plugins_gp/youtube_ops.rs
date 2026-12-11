use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "collectAdmission" => vec![
            json!({"videos":"500", "requests":"1", "size":"8388608"}),
            json!({"videos":"501", "requests":"1", "size":"8388608"}),
            json!({"videos":"1", "requests":"1", "size":"8388609"}),
            json!({"videos":"1", "requests":"0", "size":"4096"}),
            json!({"videos":"0", "requests":"1", "size":"4096"}),
        ],
        "parseReadArgs" => vec![json!({"args":[]}), json!({"args":["videos", "--id", "abc"]}), json!({"args":["videos", "--id"]}), json!({"args":["captions", "--", "value"]}), json!({"args":["playlist-items"]}), json!({"args":["unknown"]})],
        "concurrentRefreshCount" => vec![json!({"now":"0", "expiry":"60", "fail":false}), json!({"now":"0", "expiry":"61", "fail":false}), json!({"now":"0", "expiry":"61", "fail":true}), json!({"now":"18446744073709551615", "expiry":"18446744073709551615", "fail":false})],
        "readerScopeAccepted" => (0..4).map(|n| json!({"scopePresent":n & 1 != 0,"onlyReadonly":n & 2 != 0})).collect(),
        "readerAuthStatus" => (0..8).map(|n| json!({"access":n & 1 != 0,"scopePresent":n & 2 != 0,"onlyReadonly":n & 4 != 0})).collect(),
        "authorizationMatchesMethod" => ["127.0.0.1", "example.com"].into_iter().flat_map(|host| ["S256", "plain"].into_iter().map(move |method| json!({"clientId":"client", "scheme":"http", "host":host, "hasUserinfo":false, "method":method}))).collect(),
        "chunkCanContinue" => [200_u16, 307, 308, 500].into_iter().flat_map(|status| [None, Some("bytes=0-99"), Some("bytes=0-98"), Some("bytes=0-99\r\n")].into_iter().map(move |range| json!({"status":status.to_string(), "range":range, "expectedRange":"bytes=0-99"}))).collect(),
        "parseCommand" => ["list","collect","insert","auth","--help","--version","bogus"].into_iter().map(|s|json!({"args":[s]})).collect(),
        "enforceReader" => ["read","collect","write","auth","help","version"].into_iter().map(|command|json!({"command":command})).collect(),
        "credentialSource" => (0..8).map(|n|json!({"access": n & 1 != 0,"json":n & 2 != 0,"file":n & 4 != 0})).collect(),
        "scrubReason" => vec![json!({"reason":"bearer secret", "secrets":["secret"]}),json!({"reason":"safe", "secrets":[]})],
        "parseTimeout" => ["", "0", "0.5", "1", "1.5", "599", "600", "600.5", "601", "-1", "nan", "12x"].into_iter().map(|input| json!({"input":input})).collect(),
        "validVideoIds" => vec![json!({"ids":[]}),json!({"ids":[""]}),json!({"ids":["a/b","a b"]}),json!({"ids":vec!["a";50]}),json!({"ids":vec!["a";51]})],
        "collectEnvAllowed" => ["YOUTUBE_GATEWAY_ACCESS_TOKEN","YOUTUBE_GATEWAY_TOKEN_STORE_JSON","OTHER"].into_iter().map(|key|json!({"key":key})).collect(),
        "collectPayloadAllowed" => [0_u64,8388608,8388609].into_iter().map(|size|json!({"size":size.to_string()})).collect(),
        "checkRequestLimit" => (0..=3).flat_map(|requests| (0..=3).map(move |max|json!({"requests":requests.to_string(),"max":max.to_string()}))).collect(),
        "permitsWrite" => vec![json!({"forceSsl":false}),json!({"forceSsl":true})],
        "authorizationAllowed" => ["127.0.0.1","[::1]","example.com"].into_iter().flat_map(|host| ["http","https"].into_iter().flat_map(move |scheme| [true,false].into_iter().map(move |has_userinfo|json!({"clientId":"client","scheme":scheme,"host":host,"hasUserinfo":has_userinfo})))).collect(),
        "refreshNeeded" => vec![json!({"now":"0","expiresAt":null}),json!({"now":"100","expiresAt":"160"}),json!({"now":"100","expiresAt":"161"})],
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "collectAdmission" => Some((0_usize..=501, 0_usize..=1001).prop_map(|(videos, requests)| json!({"videos":videos.to_string(), "requests":requests.to_string(), "size":"4096"})).boxed()),
        "parseReadArgs" => Some((proptest::sample::select(vec!["list", "videos", "channels", "playlist-items", "captions", "bad"]), proptest::collection::vec("[-a-z]{0,10}", 0..5)).prop_map(|(resource, options)| { let mut args = vec![resource.to_owned()]; args.extend(options); json!({"args":args}) }).boxed()),
        "concurrentRefreshCount" => Some((0_u64..10000, 0_u64..10000, any::<bool>()).prop_map(|(now, expiry, fail)|json!({"now":now.to_string(),"expiry":expiry.to_string(),"fail":fail})).boxed()),
        "readerScopeAccepted" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "readerAuthStatus" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "authorizationMatchesMethod" => Some(("[a-z]{0,12}", proptest::sample::select(vec!["127.0.0.1", "[::1]", "example.com"]), proptest::sample::select(vec!["http", "https"]), any::<bool>(), proptest::sample::select(vec!["S256", "plain", "other"])).prop_map(|(client_id, host, scheme, has_userinfo, method)| json!({"clientId":client_id, "host":host, "scheme":scheme, "hasUserinfo":has_userinfo, "method":method})).boxed()),
        "chunkCanContinue" => Some((any::<u16>(), proptest::option::of("[a-zA-Z0-9=/ -]{0,30}"), "[a-zA-Z0-9=/ -]{0,30}").prop_map(|(status, range, expected_range)| json!({"status":status.to_string(), "range":range, "expectedRange":expected_range})).boxed()),
        "parseCommand" => Some(proptest::collection::vec("[a-z-]{0,15}",0..4).prop_map(|args|json!({"args":args})).boxed()),
        "enforceReader" | "credentialSource" | "permitsWrite" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "scrubReason" => Some(("[a-z ]{0,30}",proptest::collection::vec("[a-z]{0,8}",0..4)).prop_map(|(reason,secrets)|json!({"reason":reason,"secrets":secrets})).boxed()),
        "parseTimeout" => Some((0_u32..=1000).prop_map(|n| json!({"input":n.to_string()})).boxed()),
        "validVideoIds" => Some(proptest::collection::vec("[a-zA-Z0-9_/ -]{0,15}",0..55).prop_map(|ids|json!({"ids":ids})).boxed()),
        "collectEnvAllowed" => Some("[A-Z_]{1,40}".prop_map(|key|json!({"key":key})).boxed()),
        "collectPayloadAllowed" => Some((0_u64..=10000000).prop_map(|size|json!({"size":size.to_string()})).boxed()),
        "checkRequestLimit" => Some((0_u64..10000,0_u64..10000).prop_map(|(requests,max)|json!({"requests":requests.to_string(),"max":max.to_string()})).boxed()),
        "authorizationAllowed" => Some(("[a-z]{1,12}",proptest::sample::select(vec!["127.0.0.1","[::1]","example.com"]),proptest::sample::select(vec!["http","https"]),any::<bool>()).prop_map(|(client_id,host,scheme,has_userinfo)|json!({"clientId":client_id,"host":host,"scheme":scheme,"hasUserinfo":has_userinfo})).boxed()),
        "refreshNeeded" => Some((0_u64..10000,proptest::option::of(0_u64..10000)).prop_map(|(now,expires_at)|json!({"now":now.to_string(),"expiresAt":expires_at.map(|n|n.to_string())})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "readerScopeAccepted" => Some(4),
        "readerAuthStatus" => Some(8),
        "permitsWrite" => Some(2),
        "enforceReader" => Some(6),
        "credentialSource" => Some(8),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.YoutubeOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
