use serde_json::{Value, json};
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn progress(i: bool, l: bool, a: bool, h: bool) -> Value {
    json!({"inviteDone":i,"lookupDone":l,"acceptDone":a,"halted":h})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    let mut result: Vec<Value> = match function {
        "envScopeOverrideRejected" => [false, true].into_iter().map(|override_present| json!({"overridePresent":override_present})).collect(),
        "flagsFixtureAccepted" => ["empty", "inline", "noBrowser", "scope", "duplicate", "missing", "invalid", "positional"].into_iter().map(|fixture| json!({"fixture":fixture})).collect(),
        "profilesFixtureAccepted" => ["valid", "adsValid", "duplicate", "collision", "adsMissing", "unknown"].into_iter().map(|fixture| json!({"fixture":fixture})).collect(),
        "campaignTrace" => ["plan", "validate", "apply"].into_iter().flat_map(|action| [0_u64, 1, 500_000_000, 500_000_001].into_iter().flat_map(move |budget| [false, true].into_iter().map(move |confirmed| json!({"action":variant(action),"budget":budget.to_string(),"confirmed":confirmed})))).collect(),
        "removalTrace" => ["plan", "validate", "apply"].into_iter().flat_map(|action| [false, true].into_iter().map(move |confirmed| json!({"action":variant(action),"confirmed":confirmed}))).collect(),
        "linkCalls" => ["plan", "validate", "apply"]
            .into_iter()
            .flat_map(|action| {
                ["none", "invite", "lookup", "accept"]
                    .into_iter()
                    .map(move |fail_at| json!({"action":variant(action),"failAt":fail_at}))
            })
            .collect(),
        "parseObjectFixture" => [
            r#"{}"#,
            r#"{"a":[{"x":1}]}"#,
            r#"{"a":1,"b":2}"#,
            r#"{"a":1,"a":2}"#,
            r#"{"a":[{"x":1,"x":2}]}"#,
            r#"{} {}"#,
            r#"[]"#,
        ]
        .into_iter()
        .map(|input| json!({"input":input}))
        .collect(),
        "readRequest" => [
            "adsGet",
            "adsSearch",
            "adsKeywordIdeas",
            "adSenseGet",
            "adMobGet",
            "adMobReport",
            "analyticsGet",
            "analyticsReport",
            "searchConsoleGet",
            "searchConsoleQuery",
        ]
        .into_iter()
        .flat_map(|op| {
            [false, true]
                .into_iter()
                .map(move |dev| json!({"op":variant(op),"developerTokenPresent":dev}))
        })
        .collect(),
        "objectAccepted" => [false, true]
            .into_iter()
            .flat_map(|root| {
                [false, true]
                    .into_iter()
                    .map(move |unique| json!({"root":root,"unique":unique}))
            })
            .collect(),
        "removalAllowed" => {
            let mut out = Vec::new();
            for tier in ["reader", "writer", "deleter", "admin"] {
                for action in ["plan", "validate", "apply"] {
                    for valid in [false, true] {
                        for customer in [false, true] {
                            for resource in [false, true] {
                                out.push(json!({"tier":variant(tier),"action":variant(action),"valid":valid,"customerConfirmed":customer,"resourceConfirmed":resource}));
                            }
                        }
                    }
                }
            }
            out
        }
        "parseProduct" => [
            "google-ads",
            "adsense",
            "admob",
            "analytics-data",
            "search-console",
            "",
            "unknown",
            "GOOGLE-ADS",
        ]
        .into_iter()
        .map(|value| json!({"value":value}))
        .collect(),
        "parseAction" => ["plan", "validate", "apply", "", "unknown", "PLAN"]
            .into_iter()
            .map(|value| json!({"value":value}))
            .collect(),
        "productScopes" => ["reader", "writer", "deleter", "admin"]
            .into_iter()
            .flat_map(|tier| {
                [
                    "googleAds",
                    "adSense",
                    "adMob",
                    "analyticsData",
                    "searchConsole",
                ]
                .into_iter()
                .map(move |product| json!({"tier":variant(tier),"product":variant(product)}))
            })
            .collect(),
        "nextLinkStep" | "recordLink" => {
            let mut out = Vec::new();
            for i in [false, true] {
                for l in [false, true] {
                    for a in [false, true] {
                        for h in [false, true] {
                            let p = progress(i, l, a, h);
                            if function == "nextLinkStep" {
                                out.push(json!({"p":p}));
                            } else {
                                for step in ["invite", "lookup", "accept"] {
                                    for success in [false, true] {
                                        out.push(
                                            json!({"p":p,"step":variant(step),"success":success}),
                                        );
                                    }
                                }
                            }
                        }
                    }
                }
            }
            out
        }
        "campaignAllowed" => {
            let mut out = Vec::new();
            for action in ["plan", "validate", "apply"] {
                for budget in [0_u64, 1, 500_000_000, 500_000_001] {
                    for confirm in [None, Some("123"), Some("456")] {
                        out.push(json!({"action":variant(action),"budget":budget.to_string(),"customer":"123","confirmation":confirm}));
                    }
                }
            }
            out
        }
        "authFlagAllowed" => [
            "--scope",
            "--product",
            "--profile",
            "--no-browser",
            "--unknown",
        ]
        .into_iter()
        .map(|flag| json!({"flag":flag}))
        .collect(),
        _ => vec![],
    };
    match function {
        "flagsAllowed" => {
            result.extend([
                json!({"args":[],"allowed":[]}),
                json!({"args":["--no-browser"],"allowed":["--no-browser"]}),
                json!({"args":["--no-browser=true"],"allowed":["--no-browser"]}),
                json!({"args":["--scope","cloud"],"allowed":["--product"]}),
                json!({"args":["--product=a","--product=b"],"allowed":["--product"]}),
                json!({"args":["--product","--scope"],"allowed":["--product","--scope"]}),
                json!({"args":["--product=a=b"],"allowed":["--product"]}),
            ]);
            result.extend((0..256).map(|n| json!({"args":[format!("--k{n}"),format!("v{n}")],"allowed":[format!("--k{n}")]})));
        }
        "profilesAllowed" => result.extend((0..256).map(|n| json!({"id":format!(" id{n} "),"second":if n % 3 == 0 { Some(format!("ID{n}")) } else if n % 3 == 1 { Some(format!("other{n}")) } else { None },"ads":n % 2 == 0,"developer":n % 4 == 0,"collision":n % 5 == 0}))),
        "parseProduct" | "parseAction" => result.extend((0..256).map(|n| json!({"value": format!("unknown-{n}")}))),
        "authFlagAllowed" => result.extend((0..256).map(|n| json!({"flag": format!("--unknown-{n}")}))),
        "campaignAllowed" => result.extend((0..256_u64).map(|n| json!({"action":variant("apply"),"budget":n.to_string(),"customer":format!("{n}"),"confirmation":format!("{n}")}))),
        "campaignTrace" => result.extend((0..256_u64).map(|n| json!({"action":variant("apply"),"budget":n.to_string(),"confirmed":true}))),
        "linkCalls" => result.extend((0..256).map(|n| json!({"action":variant("apply"),"failAt":format!("unmatched-{n}")}))),
        _ => {}
    }
    result
}
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<Value>> {
    use proptest::strategy::Strategy;
    let values = boundaries(function);
    if values.is_empty() {
        None
    } else {
        Some(proptest::sample::select(values).boxed())
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "envScopeOverrideRejected" => Some(2),
        "nextLinkStep" => Some(16),
        "recordLink" => Some(96),
        "productScopes" => Some(20),
        "readRequest" => Some(20),
        "parseObjectFixture" => Some(7),
        "removalTrace" => Some(6),
        "flagsFixtureAccepted" => Some(8),
        "profilesFixtureAccepted" => Some(6),
        "objectAccepted" => Some(4),
        "removalAllowed" => Some(96),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.MarketingOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
