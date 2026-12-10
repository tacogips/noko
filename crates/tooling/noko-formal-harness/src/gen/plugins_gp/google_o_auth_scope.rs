//! Inputs for OAuth source selection and reauthentication.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn group(n: u16) -> Value {
    json!({"accessToken":n & 1 != 0,"tokenStoreJson":n & 2 != 0,"tokenStorePath":n & 4 != 0,"serviceAccountJson":n & 8 != 0,"serviceAccountPath":n & 16 != 0})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "requiredScopes" => ["calendar","gmail","docs","sheets","drive","analytics","marketing","ocr","service","youtube"].into_iter().flat_map(|p| ["reader","draft","sender","threads","messageBox","writer","deleter","admin","auth"].into_iter().flat_map(move |r| [None,Some("googleAds"),Some("adsense"),Some("admob"),Some("analyticsData"),Some("searchConsole")].into_iter().map(move |sub| json!({"p":{"kind":p,"fields":{}},"r":{"kind":r,"fields":{}},"sub":sub.map(|kind| json!({"kind":kind,"fields":{}}))})))).collect(),
        "revokeDecision" => vec![json!({"confirm":true}),json!({"confirm":false})],
        "selectFromGroup" => (0..32).map(|p| json!({"g":group(p)})).collect(),
        "resolveTokenSource" => (0..16).map(|n| json!({"hasExternal":n & 1 != 0,"stored":n & 2 != 0,"legacy":n & 4 != 0,"revoked":n & 8 != 0})).collect(),
        "tokenRefreshDue" => vec![json!({"now":"0","expiresAt":"0","margin":"0"}),json!({"now":u64::MAX.to_string(),"expiresAt":u64::MAX.to_string(),"margin":"1"}), json!({"now":"100","expiresAt":"109","margin":"10"}), json!({"now":"100","expiresAt":"110","margin":"10"}), json!({"now":"100","expiresAt":"111","margin":"10"})],
        "selectExternal" => (0..32)
            .flat_map(|p| {
                (0..32).map(move |q| json!({"profileGroup":group(p),"productGroup":group(q)}))
            })
            .collect(),
        "invalidRaptDecision" => vec![
            json!({"oauthError":"invalid_grant","oauthErrorSubtype":"invalid_rapt"}),
            json!({"oauthError":"other","oauthErrorSubtype":"invalid_rapt"}),
            json!({"oauthError":"invalid_grant","oauthErrorSubtype":"other"}),
            json!({"oauthError":"","oauthErrorSubtype":""}),
            json!({"oauthError":"invalid_grant","oauthErrorSubtype":""}),
            json!({"oauthError":"","oauthErrorSubtype":"invalid_rapt"}),
        ],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "revokeDecision" | "requiredScopes" | "selectFromGroup" | "resolveTokenSource" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "tokenRefreshDue" => Some((any::<u64>(),any::<u64>(),any::<u64>()).prop_map(|(n,e,m)| json!({"now":n.to_string(),"expiresAt":e.to_string(),"margin":m.to_string()})).boxed()),
        "selectExternal" => Some(
            (0u16..32, 0u16..32)
                .prop_map(|(p, q)| json!({"profileGroup":group(p),"productGroup":group(q)}))
                .boxed(),
        ),
        "invalidRaptDecision" => Some(
            ("[a-z_]{0,20}", "[a-z_]{0,20}")
                .prop_map(|(a, b)| json!({"oauthError":a,"oauthErrorSubtype":b}))
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "revokeDecision" => Some(2),
        "requiredScopes" => Some(540),
        "selectExternal" => Some(1024),
        "selectFromGroup" => Some(32),
        "resolveTokenSource" => Some(16),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.GoogleOAuthScope",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
