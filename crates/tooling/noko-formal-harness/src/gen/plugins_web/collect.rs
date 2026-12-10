use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "boundedSeenDateFixtures" => (0..=5).map(|maximum| json!({"keys":["a","b","c","d","e"],"ranks":["0","1","2","2","3"],"maximum":maximum.to_string()})).collect(),
        "boundedSeenNoDates" => [0, 1, 2, 3, 4].into_iter().map(|maximum| json!({"keys":["c","a","b"],"maximum":maximum.to_string()})).chain(std::iter::once(json!({"keys":[],"maximum":"0"}))).collect(),
        "checkRedirectCount" => ["strictPublicWeb", "fetchHttp", "fetchApiKeyed", "rest"].into_iter().flat_map(|mode| [0, 1, 3, 4, 10, 11].into_iter().map(move |count| json!({"mode":{"kind":mode,"fields":{}},"count":count.to_string()}))).collect(),
        "parseArgs" => [vec![], vec!["--help"], vec!["-V"], vec!["--unknown"], vec!["--help", "--unknown"]].into_iter().map(|args| json!({"args":args})).collect(),
        "exitCode" => [200, 399, 400, 499, 500, 599, 600].into_iter().flat_map(|status| [false, true].into_iter().map(move |fail| json!({"status":status.to_string(),"failOnHttpError":fail}))).collect(),
        "authorize" => ["http", "firecrawl", "zenrows", "kitesurf", "playwright", "agentBrowser"].into_iter().flat_map(|backend| [false, true].into_iter().flat_map(move |workflow| [false, true].into_iter().map(move |allow_private| json!({"backend":backend,"workflow":workflow,"allowPrivate":allow_private})))).collect(),
        _ => vec![],
    }
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "boundedSeenDateFixtures" => Some((proptest::collection::btree_set("[a-z]{1,5}", 0..30), 0usize..35).prop_map(|(keys, maximum)| {
            let keys = keys.into_iter().collect::<Vec<_>>();
            let ranks = (0..keys.len()).map(|i| (i % 4).to_string()).collect::<Vec<_>>();
            json!({"keys":keys,"ranks":ranks,"maximum":maximum.to_string()})
        }).boxed()),
        "boundedSeenNoDates" => Some((proptest::collection::btree_set("[a-z]{1,5}", 0..30), 0usize..35).prop_map(|(keys, maximum)| json!({"keys":keys.into_iter().rev().collect::<Vec<_>>(),"maximum":maximum.to_string()})).boxed()),
        "checkRedirectCount" => Some((proptest::sample::select(vec!["strictPublicWeb", "fetchHttp", "fetchApiKeyed", "rest"]), 0u32..100_000).prop_map(|(mode, count)| json!({"mode":{"kind":mode,"fields":{}},"count":count.to_string()})).boxed()),
        "parseArgs" => Some((proptest::sample::select(vec!["--help", "-h", "help", "--version", "-V", "--unknown"]), "[a-zA-Z0-9]{1,32}").prop_map(|(arg, suffix)| json!({"args":[arg, suffix]})).boxed()),
        "exitCode" => Some((100u16..1000, any::<bool>()).prop_map(|(status, fail)| json!({"status":status.to_string(),"failOnHttpError":fail})).boxed()),
        "authorize" => Some(proptest::sample::select(boundaries(function)).boxed()),
        _ => None,
    }
}
fn domain_size(function: &str) -> Option<usize> {
    domain(function).map(|values| values.len())
}
fn domain(function: &str) -> Option<Vec<Value>> {
    (function == "authorize").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Web.Collect",
    boundaries,
    strategy,
    exhaustive_domain_size: domain_size,
    exhaustive_domain: domain,
};
