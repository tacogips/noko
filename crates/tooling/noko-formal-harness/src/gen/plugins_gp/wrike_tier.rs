//! Inputs for Wrike tier, severity, and outbox decisions.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn v(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn inp(p: usize, t: bool, r: bool, m: usize) -> Value {
    json!({"inp":{"pagesScanned":p.to_string(),"truncated":t,"repeatedCursor":r,"correlationMatches":m.to_string()}})
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "wrikeAllowedHosts" => vec![json!({})],
        "validWrikeGraphQL" => [64, 65_535, 65_536, 65_537].into_iter()
            .flat_map(|chars| [1, 10, 11].into_iter().flat_map(move |roots| [1, 8, 9].into_iter()
                .map(move |depth| json!({"chars":chars.to_string(),"roots":roots.to_string(),"depth":depth.to_string()}))))
            .filter(|v| { let c: usize = v["chars"].as_str().unwrap_or("0").parse().unwrap_or(0); let r: usize = v["roots"].as_str().unwrap_or("0").parse().unwrap_or(0); let d: usize = v["depth"].as_str().unwrap_or("0").parse().unwrap_or(0); c >= 2 * r + 6 * d - 3 })
            .collect(),
        "tierIncludes" => ["reader", "writer", "admin"]
            .iter()
            .flat_map(|h| {
                ["reader", "writer", "admin"]
                    .iter()
                    .map(move |r| json!({"held":v(h),"required":v(r)}))
            })
            .collect(),
        "wrikeRedirectDecision" => (0..256).map(|i| redirect(i % 2 == 0, (i / 4) % 3, (i / 2) % 2 == 0, (i / 12) % 12)).collect(),
        "wrikeRetryDecision" => (200..800).map(|s| json!({"isGet":true,"didRefresh":false,"status":s.to_string(),"attempt":"0","maxAttempts":"3"})).collect(),
        "highestSeverity" => (0..256)
            .map(|i| json!({"codes":[i.to_string(),"0","6"]}))
            .chain(std::iter::once(json!({"codes":[]})))
            .collect(),
        "reconcileOutbox" => (0..260)
            .map(|i| inp(i % 13, i % 2 == 0, (i / 2) % 2 == 0, (i / 4) % 5))
            .collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
        "wrikeAllowedHosts" => Some(Just(json!({})).boxed()),
        "tierIncludes" => Some(proptest::sample::select(boundaries(f)).boxed()),
        "validWrikeGraphQL" => Some((128usize..=131_072, 1usize..=12, 1usize..=10)
            .prop_map(|(chars, roots, depth)| json!({"chars":chars.to_string(),"roots":roots.to_string(),"depth":depth.to_string()}))
            .boxed()),
        "wrikeRedirectDecision" => Some((any::<bool>(), 0usize..3, any::<bool>(), 0usize..300).prop_map(|(get,host,user,hops)| redirect(get,host,user,hops)).boxed()),
        "wrikeRetryDecision" => Some((any::<bool>(),any::<bool>(),proptest::option::of(200u16..800),0u8..8,0u8..8).prop_map(|(g,r,s,a,m)|json!({"isGet":g,"didRefresh":r,"status":s.map(|x|x.to_string()),"attempt":a.to_string(),"maxAttempts":m.to_string()})).boxed()),
        "highestSeverity" => Some(
            proptest::collection::vec(any::<u8>(), 0..12)
                .prop_map(|x| json!({"codes":x.iter().map(u8::to_string).collect::<Vec<_>>()}))
                .boxed(),
        ),
        "reconcileOutbox" => Some(
            (0usize..30, any::<bool>(), any::<bool>(), 0usize..10)
                .prop_map(|(p, t, r, m)| inp(p, t, r, m))
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    match f {
        "tierIncludes" => Some(9),
        "wrikeAllowedHosts" => Some(1),
        _ => None,
    }
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(f).map(|_| boundaries(f))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.WrikeTier",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};

fn redirect(get: bool, host: usize, user: bool, hops: usize) -> Value {
    json!({"req":{"isGet":get,"originHost":"www.wrike.com","scheme":"https","targetHost":(["www.wrike.com","app-eu.wrike.com","example.com"][host]),"port":"443","hasUserinfo":user,"hopCount":hops.to_string(),"headers":[["Authorization","synthetic"],["X-Test","value"]]}})
}
