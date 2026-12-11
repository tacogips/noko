//! Inputs restricted to the shared OCR and YouTube policy domains.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "ocrLinkedCrates" => ["ocrReader", "ocrWriter", "ocrDeleter", "ocrFull"].into_iter().map(|kind| json!({"a":{"kind":kind,"fields":{}}})).collect(),
        "youtubeLinkedCrates" => ["youtubeReader", "youtubeFull"].into_iter().map(|kind| json!({"a":{"kind":kind,"fields":{}}})).collect(),
        "youtubePinnedExecutable" => ["read", "collect", "write"].into_iter().map(|kind| json!({"a":{"kind":kind,"fields":{}}})).collect(),
        "youtubeChunkFailureDecision" => vec![json!({})],
        "ocrAllPagesStep" => [("reader",1,3,vec![],""), ("reader",1,3,vec![],"next"), ("reader",2,3,vec!["repeat"],"repeat"), ("reader",3,3,vec![],"next"), ("writer",1,3,vec![],"next")].into_iter().map(|(cap,page,max,seen,next)| json!({"cap":{"kind":cap,"fields":{}},"pageCount":page.to_string(),"maxPages":max.to_string(),"seenTokens":seen,"nextToken":next})).collect(),
        "ocrPollStep" => [(0_u64,0_u64,1_u64),(7,10,5),(10,10,5),(11,10,5),(7,10,1)].into_iter().map(|(now,deadline,interval)| json!({"now":now.to_string(),"deadline":deadline.to_string(),"interval":interval.to_string()})).collect(),
        "clientAllows" => ["reader","writer","deleter"].into_iter().flat_map(|client| ["reader","writer","deleter"].into_iter().map(move |method| json!({"clientCap":{"kind":client,"fields":{}},"methodCap":{"kind":method,"fields":{}}}))).collect(),
        "canSpliceRawDocument" => (0..8).map(|n| json!({"hasRawDocument": n & 1 != 0,"hasInlineDocument": n & 2 != 0,"hasGcsDocument": n & 4 != 0})).collect(),
        "jwtClaimsValid" => [(0,3600),(1,3601),(1,3600)].into_iter().map(|(iat,exp)| json!({"iat":iat.to_string(),"exp":exp.to_string()})).collect(),
        "ocrWriteFailureOutcome" => ["reader","writer","deleter"].into_iter().flat_map(|cap| [false,true].into_iter().map(move |b|json!({"cap":{"kind":cap,"fields":{}},"isTransportOr5xx":b}))).collect(),
        "youtubeScopeAllows" => ["readonly","forceSsl"].into_iter().flat_map(|scope| ["readOp","writeOp"].into_iter().map(move |op|json!({"a":{"kind":scope,"fields":{}},"a_1":{"kind":op,"fields":{}}}))).collect(),
        "youtubeCredPrecedence" => (0..8).map(|n| json!({"hasAccessToken": n & 1 != 0, "hasTokenStoreJson": n & 2 != 0, "hasSavedFile": n & 4 != 0})).collect(),
        "classifyOcrMethod" => ["get", "post", "patch", "put", "delete"].into_iter().flat_map(|method| (0..4).map(move |n| json!({"method":{"kind":method,"fields":{}},"isBatchDeleteDocuments":n & 1 != 0,"isListDocuments":n & 2 != 0}))).collect(),
        "ocrHostForLocation" => ["global", "us", "eu", "us-central1"].into_iter().map(|location| json!({"location":location})).collect(),
        "channelGuard" => [("", ""), ("a", "a"), ("a", "b")].into_iter().map(|(a,b)| json!({"authenticatedChannelId":a,"targetChannelId":b})).collect(),
        "validUploadSessionUrl" => ["https", "http"].into_iter().flat_map(|scheme| ["www.googleapis.com", "evil.example"].into_iter().flat_map(move |host| ["/upload/youtube/v3/videos", "/bad"].into_iter().flat_map(move |path| (0..4).map(move |n| json!({"scheme":scheme,"host":host,"path":path,"hasUserinfo":n & 1 != 0,"hasPort":n & 2 != 0}))))).collect(),
        "validVideoUpload" => [0_u64, 274877906944, 274877906945].into_iter().flat_map(|size| [0,1,100,101].into_iter().flat_map(move |title| [0,5000,5001].into_iter().map(move |desc| json!({"sizeBytes":size.to_string(),"titleLen":title.to_string(),"descBytes":desc.to_string()})))).collect(),
        "validCaptionUpload" => [0_u64,104857600,104857601].into_iter().flat_map(|size| [0,1,150,151].into_iter().map(move |name| json!({"sizeBytes":size.to_string(),"nameLen":name.to_string()}))).collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "ocrAllPagesStep" => Some((0_u32..1_000_000, any::<bool>(), any::<bool>()).prop_map(|(n, repeated, capped)| {
            let token = format!("token-{n}");
            json!({"cap":{"kind":"reader","fields":{}},"pageCount":"2","maxPages":if capped {"2"} else {"3"},"seenTokens":if repeated {vec![token.clone()]} else {vec![]},"nextToken":token})
        }).boxed()),
        "ocrPollStep" => Some((0_u64..10000,0_u64..10000,1_u64..10000).prop_map(|(now,deadline,interval)| json!({"now":now.to_string(),"deadline":deadline.to_string(),"interval":interval.to_string()})).boxed()),
        "jwtClaimsValid" => Some((0_u64..1000000, 0_u64..1000000).prop_map(|(iat,exp)| json!({"iat":iat.to_string(),"exp":exp.to_string()})).boxed()),
        "ocrLinkedCrates" | "youtubeLinkedCrates" | "youtubePinnedExecutable" | "youtubeChunkFailureDecision" | "clientAllows" | "canSpliceRawDocument" | "ocrWriteFailureOutcome" | "youtubeScopeAllows" | "classifyOcrMethod" | "youtubeCredPrecedence" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "validUploadSessionUrl" => Some(prop_oneof![
            3 => Just(json!({"scheme":"https","host":"www.googleapis.com","path":"/upload/youtube/v3/videos","hasUserinfo":false,"hasPort":false})),
            7 => (
            prop_oneof![Just("https".to_owned()), Just("http".to_owned()), "[a-z]{1,6}"],
            prop_oneof![Just("www.googleapis.com".to_owned()), "[a-z0-9]{1,10}(\\.[a-z]{2,5}){1,2}"],
            prop_oneof![Just("/upload/youtube/v3/videos".to_owned()), "/[a-z0-9/]{0,20}"],
            any::<bool>(), any::<bool>(),
            ).prop_map(|(scheme,host,path,has_userinfo,has_port)| json!({"scheme":scheme,"host":host,"path":path,"hasUserinfo":has_userinfo,"hasPort":has_port})),
        ].boxed()),
        "ocrHostForLocation" => Some("[a-z][a-z0-9]{0,12}".prop_map(|location| json!({"location":location})).boxed()),
        "channelGuard" => Some(("[a-z]{0,10}", "[a-z]{0,10}", any::<bool>()).prop_map(|(a,b,same)| json!({"authenticatedChannelId":a,"targetChannelId":if same { &a } else { &b }})).boxed()),
        "validVideoUpload" => Some((prop_oneof![0_u64..=309237645312, any::<u64>()], 0_u16..110, 0_u16..5100).prop_map(|(size,title,desc)| json!({"sizeBytes":size.to_string(),"titleLen":title.to_string(),"descBytes":desc.to_string()})).boxed()),
        "validCaptionUpload" => Some((prop_oneof![0_u64..=117964800, any::<u64>()], 0_u16..160).prop_map(|(size,name)| json!({"sizeBytes":size.to_string(),"nameLen":name.to_string()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "ocrLinkedCrates" => Some(4),
        "youtubeLinkedCrates" => Some(2),
        "youtubePinnedExecutable" => Some(3),
        "youtubeChunkFailureDecision" => Some(1),
        "clientAllows" => Some(9),
        "canSpliceRawDocument" => Some(8),
        "ocrWriteFailureOutcome" => Some(6),
        "youtubeScopeAllows" => Some(4),
        "youtubeCredPrecedence" => Some(8),
        "classifyOcrMethod" => Some(20),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.OcrYoutubePolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
