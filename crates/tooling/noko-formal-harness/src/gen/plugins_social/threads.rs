//! Boundary and hostile Threads cases.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "originPinned" => ["me", "../private", "%2e%2e/private", "https://evil.example/v1.0/me", "//evil.example/v1.0/me", "https:evil.example/v1.0/me"].into_iter().map(|path|json!({"path":path})).collect(),
        "cliOptionAccepted" => ["--good", "--good=value", "--good=", "--bad_name=value", "--=value", "--", "-a", "plain", "---", "--café"].into_iter().map(|arg|json!({"arg":arg})).collect(),
        "cliResolve" => [None,Some(""),Some("a"),Some("b")].into_iter().flat_map(|flag| [None,Some(""),Some("a"),Some("b")].into_iter().flat_map(move |primary| [None,Some(""),Some("a"),Some("b")].into_iter().map(move |legacy|json!({"flag":flag,"primary":primary,"legacy":legacy})))).collect(),
        "safeJsonNested" => ["access_token", "client_secret", "input_token", "note"].into_iter().flat_map(|key| (1..=4).map(move |depth| json!({"key":key,"value":"synthetictoken","depth":depth}))).collect(),
        "webhookJson" => [false,true].into_iter().map(|valid| json!({"syntaxValid":valid})).collect(),
        "writerMethod" => ["create","publish","repost","delete","hide-reply","unhide-reply","approve-reply","ignore-reply","oauth-exchange","token-long-lived","token-refresh","app-token","unknown"].into_iter().map(|command| json!({"command":command})).collect(),
        "formAllowed" => ["TEXT", "image", "VIDEO", "CAROUSEL", "other", ""].into_iter().flat_map(|media| [None, Some("everyone"), Some("accounts_you_follow"), Some("mentioned_only"), Some("parent_post_author_only"), Some("followers_only"), Some("invalid")].into_iter().map(move |reply| json!({"mediaType":media,"replyControl":reply}))).collect(),
        "scrubProjection" => ["access_token", "client_secret", "input_token", "note"].into_iter().flat_map(|key| ["", "synthetictoken"].into_iter().map(move |secret| json!({"key":key,"value":"synthetictoken","secret":secret}))).collect(),
        "webhookSignaturePolicy" => [false, true].into_iter().map(|signature| json!({"signatureValid":signature})).collect(),
        "authPolicy" => [false, true].into_iter().flat_map(|state| [false,true].into_iter().flat_map(move |pkce| [false,true].into_iter().map(move |redirect| json!({"statePresent":state,"pkcePresent":pkce,"redirectPinned":redirect})))).collect(),
        "publishingPolicy" => [(500, 1, 2), (500, 10, 10), (501, 1, 2), (500, 11, 2), (500, 1, 1), (500, 1, 20), (500, 1, 21)].into_iter().map(|(text, media, carousel)|json!({"textLength":text,"mediaCount":media,"carouselCount":carousel,"maxText":500,"maxMedia":10,"minCarousel":2,"maxCarousel":10})).collect(),
        "pathPrecheck" => ["me", "../private", "me/../private", "%2e%2e/private", "me/%2e%2e/private", "https://evil.example/path", "me?query", "me//posts", ""].into_iter().flat_map(|path| ["token", ""].into_iter().map(move |token| json!({"path":path,"token":token}))).collect(),
        "pageAllowed" => [None, Some(0), Some(1), Some(100), Some(101)]
            .into_iter()
            .flat_map(|limit| {
                [false, true].into_iter().flat_map(move |before| {
                    [false, true]
                        .into_iter()
                        .map(move |after| json!({"before":before,"after":after,"limit":limit}))
                })
            })
            .collect(),
        "fieldsAllowed" => vec![
            json!({"fields":["id"],"allowed":["id"]}),
            json!({"fields":["unknown"],"allowed":["id"]}),
        ],
        "webhookAllowed" => vec![
            json!({"mode":"subscribe","presented":"secret","expected":"secret"}),
            json!({"mode":"subscribe","presented":"bad","expected":"secret"}),
            json!({"mode":"subscribe","presented":"","expected":""}),
        ],
        "envAllowed" => vec![
            json!({"primary":null,"legacy":null}),
            json!({"primary":"a","legacy":"b"}),
            json!({"primary":"a","legacy":"a"}),
            json!({"primary":"","legacy":"b"}),
        ],
        "readerMethod" => [
            "me",
            "posts",
            "post",
            "replies",
            "conversation",
            "mentions",
            "ghost-posts",
            "reposts",
            "insights",
            "user-insights",
            "publishing-limit",
            "container-status",
            "keyword-search",
            "location-search",
            "location",
            "oembed",
            "profile-lookup",
            "profile-posts",
            "pending-replies",
            "token-debug",
            "delete",
            "../",
        ]
        .into_iter()
        .map(|command| json!({"command":command}))
        .collect(),
        "pollAllowed" => vec![json!({"options":["a"]}),json!({"options":["a","b"]}),json!({"options":["a","b","c","d"]}),json!({"options":["a","b","c","d","e"]})],
        "safeJsonLeaf" => ["access_token","client_secret","input_token","note"].into_iter().flat_map(|key|[false,true].into_iter().map(move |allow_tokens|json!({"key":key,"value":"synthetic","allowTokens":allow_tokens}))).collect(),
        "authStateIncluded" => ["","state"].into_iter().map(|state|json!({"state":state})).collect(),
        "tokenCommand" => [
            "oauth-exchange",
            "token-long-lived",
            "token-refresh",
            "app-token",
            "delete",
            "unknown",
        ]
        .into_iter()
        .map(|command| json!({"command":command}))
        .collect(),
        _ => vec![],
    }
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    let generated: Option<BoxedStrategy<Value>> = match function {
        "originPinned" => Some(any::<u32>().prop_map(|n| json!({"path":format!("id{n}/posts")})).boxed()),
        "pathPrecheck" => Some(any::<u32>().prop_map(|n| json!({"path":format!("id{n}/posts"),"token":"token"})).boxed()),
        "writerMethod" => Some(any::<u32>().prop_map(|n| json!({"command":format!("unknown{n}")})).boxed()),
        "cliOptionAccepted" => Some(any::<u32>().prop_map(|n| json!({"arg":format!("--flag{n}=value")})).boxed()),
        "cliResolve" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,b)| json!({"flag":if b {Some(format!("flag{n}"))} else {None},"primary":format!("value{n}"),"legacy":null})).boxed()),
        "safeJsonNested" => Some((any::<u32>(),1u32..5).prop_map(|(n,depth)| json!({"key":"access_token","value":format!("value{n}"),"depth":depth})).boxed()),
        "scrubProjection" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,b)| {let value=format!("value{n}"); json!({"key":if b {"access_token"} else {"note"},"value":value,"secret":if b {""} else {value.as_str()}})}).boxed()),
        "formAllowed" => Some(any::<u32>().prop_map(|n| json!({"mediaType":format!("invalid{n}"),"replyControl":null})).boxed()),
        "publishingPolicy" => Some((0u32..1001,0u32..21,0u32..21).prop_map(|(t,m,c)|json!({"textLength":t,"mediaCount":m,"carouselCount":c,"maxText":500,"maxMedia":10,"minCarousel":2,"maxCarousel":10})).boxed()),
        "pageAllowed" => Some((any::<bool>(),any::<bool>(),any::<u32>()).prop_map(|(before,after,limit)| json!({"before":before,"after":after,"limit":limit})).boxed()),
        "fieldsAllowed" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,allowed)| { let field=format!("field{n}"); json!({"fields":[field],"allowed":if allowed {vec![field]} else {vec![]}}) }).boxed()),
        "webhookAllowed" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,same)| {let token=format!("token{n}"); json!({"mode":"subscribe","presented":token,"expected":if same {token.clone()} else {"different".to_owned()}})}).boxed()),
        "envAllowed" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,same)| {let token=format!("token{n}"); json!({"primary":token,"legacy":if same {token.clone()} else {"different".to_owned()}})}).boxed()),
        "readerMethod" | "tokenCommand" => Some(any::<u32>().prop_map(|n|json!({"command":format!("unknown{n}")})).boxed()),
        "pollAllowed" => Some((any::<u32>(),1usize..6).prop_map(|(n,count)|json!({"options":(0..count).map(|i|format!("option{n}_{i}")).collect::<Vec<_>>()})).boxed()),
        "safeJsonLeaf" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,allow)|json!({"key":"access_token","value":format!("value{n}"),"allowTokens":allow})).boxed()),
        "authStateIncluded" => Some(any::<u32>().prop_map(|n|json!({"state":format!("state{n}")})).boxed()),
        _ => None,
    };
    if generated.is_some() {
        return generated;
    }
    let values = boundaries(function);
    if values.is_empty() {
        None
    } else {
        Some(proptest::sample::select(values).boxed())
    }
}
fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|values| values.len())
}
fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    matches!(
        function,
        "webhookJson" | "webhookSignaturePolicy" | "authPolicy"
    )
    .then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.Threads",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
