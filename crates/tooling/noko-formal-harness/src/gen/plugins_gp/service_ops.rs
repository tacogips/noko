use serde_json::{Value, json};
pub fn boundaries(function: &str) -> Vec<Value> {
    let mut cases: Vec<Value> = match function {
        "validOperationName" => ["operations/../evil", "https://evil/operations/x", "projects/other/operations/x", "operations//x", "operations/~", "operations/x", "", "."].into_iter().map(|name| json!({"name": name})).collect(),
        "pollingOutcome" => [false, true].into_iter().flat_map(|committed| [false, true].into_iter().map(move |poll_succeeded| json!({"committed": committed, "pollSucceeded": poll_succeeded}))).collect(),
        "requestSummary" => vec![json!({"tier":"read", "project":"..", "tokenPresent":true}), json!({"tier":"write", "project":"p", "tokenPresent":false}), json!({"tier":"billing", "project":"p", "tokenPresent":true}), json!({"tier":"quota-write", "project":"../other", "tokenPresent":true}), json!({"tier":"quota-remove", "project":"..", "tokenPresent":true})],
        "iamProjectValid" => ["", "..", "../x", "a_b", "a-b", "é"].into_iter().map(|id| json!({"id": id})).collect(),
        "inlineFlagValid" => vec![json!({"name":"--", "value":"x"}), json!({"name":"--no-browser", "value":"x"}), json!({"name":"--x", "value":""})],
        "credentialName" => [false, true].into_iter().flat_map(|explicit| [false, true].into_iter().flat_map(move |canonical| [false, true].into_iter().flat_map(move |legacy| [false, true].into_iter().map(move |revoked| json!({"explicit": explicit, "canonical": canonical, "legacy": legacy, "revoked": revoked}))))).collect(),
        "billingReplayAllowed" => [false, true]
            .into_iter()
            .flat_map(|tampered| {
                [false, true]
                    .into_iter()
                    .map(move |replay| json!({"tampered": tampered, "replay": replay}))
            })
            .collect(),
        "scrubText" => vec![
            json!({"text": "https://example.test/?access_token=secret", "token": "secret"}),
            json!({"text": "secret secret", "token": "secret"}),
            json!({"text": "[REDACTED]", "token": "REDACTED"}),
            json!({"text": "url?token=RED", "token": "RED"}),
            json!({"text": "D]xD]", "token": "D]x"}),
            json!({"text": "nothing", "token": "secret"}),
        ],
        "checkAllowed" => vec![
            json!({"flags": [], "allowed": []}),
            json!({"flags": ["--project"], "allowed": ["--project"]}),
            json!({"flags": ["--scope"], "allowed": ["--project"]}),
        ],
        "validSegment" => [
            "",
            ".",
            "..",
            "a",
            "project-1",
            "a_b.c",
            "../x",
            "a/b",
            "é",
            "~",
        ]
        .into_iter()
        .map(|value| json!({"value": value}))
        .collect(),
        "quotaAllowed" => [-2_i64, -1, 0, 1, i64::MAX]
            .into_iter()
            .map(|value| json!({"value": value.to_string()}))
            .collect(),
        "classifyApiKeysFailure" => [0_u16, 200, 400, 429, 499, 500, 599, 600, u16::MAX]
            .into_iter()
            .flat_map(|status| {
                [false, true].into_iter().map(
                    move |exhausted| json!({"status": status.to_string(), "exhausted": exhausted}),
                )
            })
            .collect(),
        _ => vec![],
    };
    for n in 0..256_u16 {
        let case = match function {
            "validOperationName" => {
                Some(json!({"name": format!("projects/project-{n}/operations/id-{n}")}))
            }
            "requestSummary" => Some(
                json!({"tier": (["read", "write", "remove", "quota-read", "quota-write", "quota-remove", "billing"][usize::from(n % 7)]), "project": format!("project-{n}"), "tokenPresent": n % 2 == 0}),
            ),
            "iamProjectValid" => Some(json!({"id": format!("project-{n}")})),
            "inlineFlagValid" => Some(
                json!({"name": format!("--flag-{n}"), "value": if n % 2 == 0 {"value"} else {""}}),
            ),
            "scrubText" => {
                Some(json!({"text": format!("url?token=secret-{n}"), "token": "secret"}))
            }
            "checkAllowed" => Some(
                json!({"flags": [format!("--flag-{n}")], "allowed": if n % 2 == 0 { vec![format!("--flag-{n}")] } else { vec![] }}),
            ),
            "validSegment" => Some(json!({"value": format!("project-{n}")})),
            "quotaAllowed" => Some(json!({"value": (i64::from(n) - 128).to_string()})),
            "classifyApiKeysFailure" => {
                Some(json!({"status": (u64::from(n) + 300).to_string(), "exhausted": n % 2 == 0}))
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
        "validOperationName"
        | "pollingOutcome"
        | "requestSummary"
        | "iamProjectValid"
        | "inlineFlagValid"
        | "quotaAllowed"
        | "classifyApiKeysFailure"
        | "validSegment"
        | "checkAllowed"
        | "scrubText"
        | "billingReplayAllowed"
        | "credentialName" => Some(proptest::sample::select(boundaries(function)).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "pollingOutcome" => Some(4),
        "credentialName" => Some(16),
        "billingReplayAllowed" => Some(4),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.ServiceOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
