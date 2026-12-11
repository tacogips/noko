//! Inputs for the campaign budget limit.
use serde_json::{Value, json};
pub fn boundaries(function: &str) -> Vec<Value> {
    let mut cases: Vec<Value> = match function {
        "maxCampaignBudgetMicros" => vec![json!({})],
        "marketingNetworkCalls" | "marketingValidateOnly" | "admobAllows" => ["plan", "validate", "apply"].into_iter().map(|kind| json!({"a":{"kind":kind,"fields":{}}})).collect(),
        "marketingLinkedCrates" | "marketingTierCrate" => ["reader", "writer", "deleter", "admin"].into_iter().map(|kind| json!({"a":{"kind":kind,"fields":{}}})).collect(),
        "serviceLinkedCrates" | "serviceTierCrate" => ["auth", "reader", "writer", "deleter", "admin"].into_iter().map(|kind| json!({"a":{"kind":kind,"fields":{}}})).collect(),
        "applyBillingPlan" => {
            let base = json!({"planId":"p", "expectedDigest":"d", "actualDigest":"d", "signatureValid":true, "expiresAt":"100", "expectedFingerprint":"f", "liveFingerprint":"f"});
            let mut cases = Vec::new();
            cases.push(json!({"now":"1", "plan":base, "store":[]}));
            cases.push(json!({"now":"100", "plan":base, "store":[]}));
            cases.push(json!({"now":"1", "plan":base, "store":[["p",null]]}));
            for (key,value) in [("actualDigest",json!("changed")),("signatureValid",json!(false)),("liveFingerprint",json!("changed"))] { let mut plan = base.clone(); plan[key] = value; cases.push(json!({"now":"1", "plan":plan, "store":[]})); }
            cases
        },
        "serviceAllows" => ["auth","reader","writer","deleter","admin"].into_iter().flat_map(|tier| ["readOp","writeOp","deleteOp","billingAdminOp"].into_iter().map(move |op| json!({"a":{"kind":tier,"fields":{}},"b":{"kind":op,"fields":{}}}))).collect(),
        "apiKeysErrorCode" => [0u64,199,300,400,429,499,500,599,600,65535].into_iter().map(|n| json!({"status":n.to_string()})).collect(),
        "validQuotaOverride" => [-2i64, -1, 0, 1, i64::MAX].into_iter().map(|v| json!({"v":v.to_string()})).collect(),
        "canApplyCampaign" => [0u64, 499_999_999, 500_000_000, 500_000_001].into_iter().flat_map(|budget| ["a", "b"].into_iter().map(move |confirm| json!({"budgetMicros":budget.to_string(),"confirmCustomer":confirm,"targetCustomer":"a"}))).collect(),
        "stepLink" | "linkCompleted" => {
            let mut result = Vec::new();
            for (i,l,a) in [(false,false,false),(true,false,false),(true,true,false),(true,true,true)] {
                for halted in [false,true] { for kind in ["invite","lookup","accept"] {
                    let p=json!({"inviteDone":i,"lookupDone":l,"acceptDone":a,"halted":halted});
                    let step=json!({"kind":kind,"fields":{}});
                    if function == "stepLink" { for success in [false,true] { result.push(json!({"p":p,"step":step,"success":success})); } }
                    else { result.push(json!({"p":p,"a":step})); }
                } }
            }
            result
        },
        "pollNextSleep" => {
            let values = [
                0u64, 1, 2, 3, 4, 5, 10, 59, 60, 61, 99, 100, 101, 255, 256, 999_999, 1_000_000,
            ];
            values
                .into_iter()
                .flat_map(|interval| {
                    values.into_iter().map(move |remaining| {
                    json!({"interval": interval.to_string(), "remaining": remaining.to_string()})
                })
                })
                .collect()
        }
        "canPoll" => {
            let values = [
                0u64, 1, 2, 3, 4, 5, 10, 59, 60, 61, 99, 100, 101, 255, 999_999, 1_000_000,
            ];
            values
                .into_iter()
                .flat_map(|now| {
                    values.into_iter().map(move |deadline| {
                    json!({"now": now.to_string(), "deadline": deadline.to_string()})
                })
                })
                .collect()
        }
        _ => vec![],
    };
    for n in 0..256_u64 {
        let case = match function {
            "validQuotaOverride" => Some(json!({"v": (n as i64 - 128).to_string()})),
            "apiKeysErrorCode" => Some(json!({"status": (n + 300).to_string()})),
            "canApplyCampaign" => Some(
                json!({"budgetMicros": (499_999_900 + n).to_string(), "confirmCustomer": if n % 2 == 0 { "a" } else { "b" }, "targetCustomer": "a"}),
            ),
            "applyBillingPlan" => {
                let id = format!("plan-{n}");
                let plan = json!({"planId":id, "expectedDigest":"d", "actualDigest":if n % 4 == 0 {"changed"} else {"d"}, "signatureValid": n % 4 != 1, "expiresAt":"100", "expectedFingerprint":"f", "liveFingerprint":if n % 4 == 2 {"changed"} else {"f"}});
                Some(json!({"now": if n % 4 == 3 {"100"} else {"1"}, "plan":plan, "store":[]}))
            }
            _ => None,
        };
        if let Some(case) = case {
            cases.push(case);
        }
    }
    cases
}
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<Value>> {
    use proptest::strategy::Strategy;
    match function {
        "maxCampaignBudgetMicros"
        | "pollNextSleep"
        | "canPoll"
        | "marketingNetworkCalls"
        | "marketingValidateOnly"
        | "validQuotaOverride"
        | "serviceAllows"
        | "applyBillingPlan"
        | "marketingLinkedCrates"
        | "marketingTierCrate"
        | "serviceLinkedCrates"
        | "serviceTierCrate"
        | "apiKeysErrorCode"
        | "admobAllows"
        | "canApplyCampaign"
        | "stepLink"
        | "linkCompleted" => Some(proptest::sample::select(boundaries(function)).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "maxCampaignBudgetMicros" => Some(1),
        "marketingNetworkCalls" | "marketingValidateOnly" | "admobAllows" => Some(3),
        "marketingLinkedCrates" | "marketingTierCrate" => Some(4),
        "serviceLinkedCrates" | "serviceTierCrate" => Some(5),
        "serviceAllows" => Some(20),
        // The adapter rejects progress where lookup precedes invite or accept
        // precedes lookup. Its remaining domain has four ordered completion
        // states, each with either halted value, and three steps. This is an
        // adapter-domain enumeration, not all structurally possible states;
        // inconsistent completion states remain outside this differential check.
        "stepLink" => Some(48),
        "linkCompleted" => Some(24),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.MarketingServicePolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
