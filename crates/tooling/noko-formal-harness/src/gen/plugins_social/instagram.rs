//! Boundary and hostile Instagram inputs.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn signature(size: usize, upper: bool) -> String {
    let digest = ring::hmac::sign(
        &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, b"test-key"),
        &vec![b'x'; size],
    );
    let hex = digest
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    format!(
        "sha256={}",
        if upper { hex.to_ascii_uppercase() } else { hex }
    )
}
fn authenticated_case(valid: bool, nonempty: bool, matching: bool, size: usize) -> Value {
    let seed = if valid {
        r#"{"field":"x","value":0}"#
    } else {
        "{"
    };
    let mut body = seed.as_bytes().to_vec();
    body.resize(size, b' ');
    let secret: &[u8] = if nonempty { b"test-key" } else { b"" };
    let digest = ring::hmac::sign(
        &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, secret),
        &body,
    )
    .as_ref()
    .iter()
    .map(|b| format!("{b:02x}"))
    .collect::<String>();
    let signature = if matching {
        format!("sha256={digest}")
    } else {
        "sha1=bad".to_owned()
    };
    json!({"signature":signature,"bodySize":size.to_string(),"macOk":matching,"secretNonempty":nonempty,"decoded":valid})
}
fn cases(function: &str) -> Vec<Value> {
    match function {
        "identifierAllowed" => ["", "42", "abc_-", "a/b", "%2F", "a.b", "a b"].into_iter().map(|identifier|json!({"identifier":identifier})).collect(),
        "pagingAllowed" => [0u64,1,4294967295,4294967296].into_iter().map(|limit|json!({"limit":limit.to_string()})).collect(),
        "duplicateOptionsAllowed" => [0, 1, 2, 3].into_iter().map(|count| json!({"count":count.to_string()})).collect(),
        "ruploadAllowed" => ["https://rupload.facebook.com/path", "http://rupload.facebook.com/path", "https://other.example/path", "https://user@rupload.facebook.com/path", "https://rupload.facebook.com:443/path", "https://ruplоad.facebook.com/path", "https://rupload.facebook.com/path?q=1", "https://rupload.facebook.com/path#fragment"].into_iter().map(|raw|json!({"raw":raw})).collect(),
        "redactSingle" => [("a token token", "token"), ("aaaa", "aa"), ("nothing", ""), ("secret", "secret"), ("RED", "RED"), ("XX[", "X["), ("abc123 abc123", "abc123")].into_iter().map(|(message,secret)|json!({"message":message,"secret":secret})).collect(),
        "writerPreflight" => [vec![], vec!["config","validate"], vec!["doctor"], vec!["publish"], vec!["media","list"], vec!["upload","file"]].into_iter().flat_map(|command| [false,true].into_iter().flat_map(move |offline| { let command=command.clone(); [false,true].into_iter().map(move |confirmed|json!({"command":command,"offline":offline,"confirmed":confirmed})) })).collect(),
        "readerPreflight" => [vec![],vec!["config","validate"],vec!["doctor"],vec!["publish"],vec!["media","list"],vec!["accounts"],vec!["live-media"]].into_iter().flat_map(|command| [false,true].into_iter().map(move |offline|json!({"command":command,"offline":offline}))).collect(),
        "mutationAllowed" => [vec![],vec!["publish","create","123","file"],vec!["publish","create","123"],vec!["moderate","delete","123"],vec!["send","quick-replies","123","recipient","file"],vec!["send","quick-replies","123","","file"],vec!["shopping","tags","","file"],vec!["unknown","set","123","file"],vec!["moderate","delete","123","extra"]].into_iter().map(|command|json!({"command":command})).collect(),
        "readMediaPath" | "readPlanAllowed" => [("123",None),("123",Some("abc_=")),("123",Some("a/b")),("../x",None),("",None),("abc",Some(""))].into_iter().map(|(identifier,cursor)|json!({"identifier":identifier,"cursor":cursor})).collect(),
        "configSecretAllowed" => ["env:NAME","kinko:name","env:","literal:abc","env:a:b","", "ENV:X"].into_iter().map(|value|json!({"value":value})).collect(),
        "subscriptionAllowed" => [("123","token",None),("bad-id","token",None),("123","",None),("123","token",Some(vec![])),("123","token",Some(vec!["comments", "messages"])),("123","token",Some(vec!["bad-field"]))].into_iter().map(|(account,token,fields)|json!({"account":account,"token":token,"fields":fields})).collect(),
        "productTagsAllowed" => (0..=6).flat_map(|count| [false,true].into_iter().flat_map(move |outer| [false,true].into_iter().map(move |item|json!({"count":count.to_string(),"productId":"123","unknownOuter":outer,"unknownItem":item})))).chain(std::iter::once(json!({"count":"1","productId":" ","unknownOuter":false,"unknownItem":false}))).collect(),
        "readDecodeAllowed" => [false,true].into_iter().flat_map(|valid| [false,true].into_iter().flat_map(move |object| [false,true].into_iter().map(move |error|json!({"syntaxValid":valid,"isObject":object,"hasError":error})))).collect(),
        "graphScheme" => [false, true].into_iter().flat_map(|instagram| {
            let host = if instagram { "graph.instagram.com" } else { "graph.facebook.com" };
            ["me/media".to_owned(), "../x".to_owned(), "/v26.0/x".to_owned(), "me/%2F".to_owned(), format!("http://{host}/v26.0/x")]
                .into_iter().map(move |path| json!({"instagram":instagram,"path":path}))
        }).collect(),
        "authenticatedDecodeAllowed" => [false,true].into_iter().flat_map(|valid| [false,true].into_iter().flat_map(move |nonempty| [false,true].into_iter().map(move |matching|authenticated_case(valid,nonempty,matching,32)))).chain(std::iter::once(authenticated_case(true,true,true,1_048_577))).collect(),
        "deleteRequestPath" => ["123", "ab_-", "", "../evil", "a/b", "%2F"].into_iter().flat_map(|target| [false,true].into_iter().map(move |payload_empty|json!({"target":target,"payloadEmpty":payload_empty}))).collect(),
        "schemaListAllowed" => ["quick_replies","button_template","ice_breakers","persistent_menu"].into_iter().flat_map(|schema| [0,1,3,4,5,13,14].into_iter().flat_map(move |count| [false,true].into_iter().flat_map(move |outer| [false,true].into_iter().map(move |item|json!({"schema":schema,"count":count.to_string(),"unknownOuter":outer,"unknownItem":item}))))).collect(),
        "configProfileAllowed" => [("id","meta-instagram","read","env:TOKEN",false,false),("id","meta-instagram","write","kinko:x",false,false),("","meta-instagram","read","env:X",false,false),("id","other","read","env:X",false,false),("id","meta-instagram","admin","env:X",false,false),("id","meta-instagram","read","literal:x",false,false),("id","meta-instagram","read","env:X",true,false),("id","meta-instagram","read","env:X",false,true)].into_iter().map(|(id,provider,access_mode,secret_ref,duplicate_id,unknown_key)|json!({"id":id,"provider":provider,"accessMode":access_mode,"secretRef":secret_ref,"duplicateId":duplicate_id,"unknownKey":unknown_key})).collect(),
        "webhookDecodeAllowed" => ["single","array","badchanges","invalid"].into_iter().flat_map(|shape| ["story_insights","other",""].into_iter().flat_map(move |field| [false,true].into_iter().map(move |value_object|json!({"shape":shape,"field":field,"valueObject":value_object})))).collect(),
        "servicePath" => ["create","publish","reply","hide","unhide","comments","mention","delete","appeal","resumable","send","privateReply","react","senderAction","uploadAttachment","profile","productTags","unknown"].into_iter().flat_map(|operation| ["123","a_-","../bad",""].into_iter().map(move |target|json!({"operation":operation,"target":target}))).collect(),
        "configProfileSelect" => vec![json!({"ids":[],"modes":[],"defaultId":null,"selectedId":null,"mode":"read"}),json!({"ids":["a","b"],"modes":["read","write"],"defaultId":null,"selectedId":null,"mode":"read"}),json!({"ids":["a","b"],"modes":["read","write"],"defaultId":"b","selectedId":null,"mode":"read"}),json!({"ids":["a","b"],"modes":["read","write"],"defaultId":"b","selectedId":"a","mode":"read"}),json!({"ids":["a"],"modes":["read"],"defaultId":null,"selectedId":"missing","mode":"read"}),json!({"ids":["a","a"],"modes":["read","write"],"defaultId":"a","selectedId":null,"mode":"write"})],
        "redactTokens" => [("abcdef abc",vec!["abc","abcdef"]),("abc",vec!["", "abc"]),("secret",vec!["secret","REDACTED"]),("abba",vec!["ab","ba"]),("nothing",vec![]),("RED XX[ abc123",vec!["RED","X[","abc123"])].into_iter().map(|(message,secrets)|json!({"message":message,"secrets":secrets})).collect(),
        "readPlanPath" => ["account","media","comments","insights","stories","oembed","hashtags","mentions","shopping","messaging","unknown"].into_iter().flat_map(|operation| [("123",None),("a_-",Some("abc=")),("../x",None),("abc",Some("a/b"))].into_iter().map(move |(identifier,cursor)|json!({"operation":operation,"identifier":identifier,"cursor":cursor}))).collect(),
        "safeCursor" => ["", "abc_=-9", "a&b", "a#b", "%2F", "x\ny", &"a".repeat(1024)].into_iter().map(|cursor|json!({"cursor":cursor})).collect(),
        "challengeResponse" => [("subscribe","token","token"),("subscribe","token","tokeN"),("subscribe","",""),("other","token","token")].into_iter().map(|(mode,expected,supplied)|json!({"mode":mode,"expected":expected,"supplied":supplied})).collect(),
        "signatureAllowed" => { let mut v = ["", "sha1=abcd", "sha256=00"].into_iter().map(|s|json!({"signature":s,"bodySize":"0","macOk":false})).collect::<Vec<_>>(); for n in [0,1,1_048_576,1_048_577] { for upper in [false,true] { v.push(json!({"signature":signature(n,upper),"bodySize":n.to_string(),"macOk":true})); } } v },
        "messagingAllowed" => ["facebook","instagram"].into_iter().flat_map(|login| [false,true].into_iter().flat_map(move |private| [false,true].into_iter().map(move |human|json!({"login":login,"privateReply":private,"humanAgent":human,"scopes":["instagram_basic","instagram_manage_messages","pages_manage_metadata","instagram_manage_comments","pages_read_engagement","instagram_business_basic","instagram_business_manage_messages","instagram_business_manage_comments"],"features":[]})))).chain(std::iter::once(json!({"login":"facebook","privateReply":false,"humanAgent":true,"scopes":[],"features":["human_agent"]}))).collect(),
        "confirmationAllowed" => [true,false].into_iter().map(|confirmed|json!({"confirmed":confirmed})).collect(),
        "jsonAllowed" => [1,262_144,262_145].into_iter().flat_map(|n|[false,true].into_iter().map(move |valid|json!({"byteCount":n.to_string(),"syntaxValid":valid}))).collect(),
        "readerProfileAllowed" => ["read","write", "", "READ"].into_iter().map(|access|json!({"accessMode":access})).collect(),
        _ => vec![],
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    cases(function)
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    let result: BoxedStrategy<Value> = match function {
        "pagingAllowed" => any::<u32>().prop_map(|n|json!({"limit":n.to_string()})).boxed(),
        "safeCursor" => "[a-zA-Z0-9_=%/#&-]{0,40}".prop_map(|cursor|json!({"cursor":cursor})).boxed(),
        "identifierAllowed" => "[a-zA-Z0-9_/%.-]{0,40}".prop_map(|identifier|json!({"identifier":identifier})).boxed(),
        "duplicateOptionsAllowed" => (0u16..1001).prop_map(|count|json!({"count":count.to_string()})).boxed(),
        "readPlanPath" => (0usize..11, any::<u32>(), any::<bool>()).prop_map(|(op,n,has)|json!({"operation":(["account","media","comments","insights","stories","oembed","hashtags","mentions","shopping","messaging","unknown"][op]),"identifier":format!("id{n}"),"cursor":if has {Some(format!("c{n}="))} else {None}})).boxed(),
        "readPlanAllowed" | "readMediaPath" => (any::<u32>(),any::<bool>()).prop_map(|(n,has)|json!({"identifier":format!("id{n}"),"cursor":if has {Some(format!("c{n}="))} else {None}})).boxed(),
        "servicePath" => (0usize..18,any::<u32>()).prop_map(|(op,n)|json!({"operation":(["create","publish","reply","hide","unhide","comments","mention","delete","appeal","resumable","send","privateReply","react","senderAction","uploadAttachment","profile","productTags","unknown"][op]),"target":format!("id{n}")})).boxed(),
        "deleteRequestPath" => (any::<u32>(),any::<bool>()).prop_map(|(n,empty)|json!({"target":format!("id{n}"),"payloadEmpty":empty})).boxed(),
        "ruploadAllowed" => (any::<u32>(),any::<bool>()).prop_map(|(n,good)|json!({"raw":format!("https://{}/p{n}",if good {"rupload.facebook.com"} else {"other.example"})})).boxed(),
        "graphScheme" => (any::<bool>(), proptest::collection::vec("[a-zA-Z0-9_-]{1,20}", 1..5)).prop_map(|(instagram, segments)|json!({"instagram":instagram,"path":segments.join("/")})).boxed(),
        "redactSingle" => (any::<u32>(),any::<bool>()).prop_map(|(n,matched)|json!({"message":format!("prefix{n}suffix"),"secret":if matched {n.to_string()} else {"absent".to_owned()}})).boxed(),
        "redactTokens" => any::<u32>().prop_map(|n|json!({"message":format!("prefix{n}suffix"),"secrets":[n.to_string(),"prefix".to_owned()]})).boxed(),
        "writerPreflight" => (any::<u32>(),any::<bool>(),any::<bool>()).prop_map(|(n,offline,confirmed)|json!({"command":["publish",&format!("x{n}")],"offline":offline,"confirmed":confirmed})).boxed(),
        "readerPreflight" => (any::<u32>(),any::<bool>()).prop_map(|(n,offline)|json!({"command":["media",&format!("x{n}")],"offline":offline})).boxed(),
        "mutationAllowed" => any::<u32>().prop_map(|n|json!({"command":["moderate","delete",&format!("id{n}")]})).boxed(),
        "configSecretAllowed" => (any::<u32>(),any::<bool>()).prop_map(|(n,valid)|json!({"value":format!("{}:{n}",if valid {"env"} else {"literal"})})).boxed(),
        "subscriptionAllowed" => (any::<u32>(),any::<bool>()).prop_map(|(n,sub)|json!({"account":format!("id{n}"),"token":"token","fields":if sub {Some(vec!["comments"])} else {None}})).boxed(),
        "productTagsAllowed" => (0u8..9,any::<u32>(),any::<bool>(),any::<bool>()).prop_map(|(count,n,outer,item)|json!({"count":count.to_string(),"productId":format!("p{n}"),"unknownOuter":outer,"unknownItem":item})).boxed(),
        "configProfileAllowed" => (any::<u32>(),any::<bool>(),any::<bool>()).prop_map(|(n,dup,unknown)|json!({"id":format!("id{n}"),"provider":"meta-instagram","accessMode":"read","secretRef":"env:TOKEN","duplicateId":dup,"unknownKey":unknown})).boxed(),
        "configProfileSelect" => (any::<u32>(),any::<bool>()).prop_map(|(n,same)| {let id=format!("id{n}"); json!({"ids":[id],"modes":["read"],"defaultId":null,"selectedId":if same {Some(id)} else {None},"mode":"read"})}).boxed(),
        "webhookDecodeAllowed" => (any::<u32>(),any::<bool>()).prop_map(|(n,obj)|json!({"shape":"single","field":format!("field{n}"),"valueObject":obj})).boxed(),
        "challengeResponse" => (any::<u32>(),any::<bool>()).prop_map(|(n,same)| {let token=format!("token{n}"); json!({"mode":"subscribe","expected":token,"supplied":if same {token.clone()} else {format!("x{token}")}})}).boxed(),
        "signatureAllowed" => (0usize..4096,any::<bool>()).prop_map(|(size,good)|json!({"signature":if good {signature(size,false)} else {"sha1=bad".to_owned()},"bodySize":size.to_string(),"macOk":good})).boxed(),
        "authenticatedDecodeAllowed" => (24usize..4096,any::<bool>(),any::<bool>(),any::<bool>()).prop_map(|(size,valid,secret,matching)|authenticated_case(valid,secret,matching,size)).boxed(),
        "messagingAllowed" => (any::<u32>(),any::<bool>()).prop_map(|(n,human)|json!({"login":"instagram","privateReply":false,"scopes":["instagram_business_basic","instagram_business_manage_messages",&format!("extra{n}")],"features":[],"humanAgent":human})).boxed(),
        "jsonAllowed" => (1u32..262_146,any::<bool>()).prop_map(|(n,valid)|json!({"byteCount":n.to_string(),"syntaxValid":valid})).boxed(),
        "readerProfileAllowed" => any::<u32>().prop_map(|n|json!({"accessMode":format!("mode{n}")})).boxed(),
        "schemaListAllowed" => (0usize..4,0u8..16,any::<bool>(),any::<bool>()).prop_map(|(s,n,outer,item)|json!({"schema":(["quick_replies","button_template","ice_breakers","persistent_menu"][s]),"count":n.to_string(),"unknownOuter":outer,"unknownItem":item})).boxed(),
        _ => { let values = exhaustive_domain(function)?; proptest::sample::select(values).boxed() },
    };
    Some(result)
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "confirmationAllowed" | "readDecodeAllowed" => Some(cases(function)),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.Instagram",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
