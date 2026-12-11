//! Contract checks for OpenRouter Decisions requests.
use noko_ai_agents::utilities::openrouter_decisions::{
    DecisionsRequest, ModelFamily, RequestViolation, validate_request,
};
use proptest::prelude::*;
use serde_json::{Value, json};

fn request() -> Value {
    json!({"model":"perplexity/pplx-decider-v1.3","state":"context","questions":{"answer":{"type":"noul","instructions":"classify"}}})
}
fn valid(value: Value) -> bool {
    serde_json::from_value::<DecisionsRequest>(value)
        .ok()
        .is_some_and(|req| validate_request(&req).is_ok())
}

proptest! {
    #[test]
    fn question_keys_accept_exact_contract_charset(key in "[A-Za-z0-9_-]{1,64}") {
        let mut req = request();
        req["questions"] = json!({(key): {"type":"noul","instructions":"classify"}});
        prop_assert!(valid(req));
    }
    #[test]
    fn question_keys_reject_invalid_characters(ch in "[^A-Za-z0-9_-]") {
        let mut req = request();
        req["questions"] = json!({(format!("a{ch}b")): {"type":"noul","instructions":"classify"}});
        prop_assert!(!valid(req));
    }
}

#[test]
fn key_length_boundaries_and_required_fields() {
    for (len, expected) in [(0, false), (1, true), (64, true), (65, false)] {
        let mut req = request();
        req["questions"] = json!({("a".repeat(len)): {"type":"noul","instructions":"classify"}});
        assert_eq!(valid(req), expected, "length {len}");
    }
    for (field, value) in [
        ("model", json!("")),
        ("state", json!("")),
        ("questions", json!({})),
    ] {
        let mut req = request();
        req[field] = value;
        assert!(!valid(req), "{field}");
    }
}

#[test]
fn noul_requires_instructions_or_criteria_for_all_families() {
    for model in [
        "perplexity/pplx-decider-v1.3",
        "typesafe/jev-1.14",
        "other/model",
    ] {
        for (question, expected) in [
            (json!({"type":"noul"}), false),
            (json!({"type":"noul","instructions":"classify"}), true),
            (
                json!({"type":"noul","criteria":{"true":"yes","false":"no"}}),
                true,
            ),
        ] {
            let mut req = request();
            req["model"] = json!(model);
            req["questions"]["answer"] = question.clone();
            assert_eq!(valid(req), expected, "{model}: {question}");
        }
    }
}

#[test]
fn question_rules_and_model_families() {
    let cases = [
        (json!({"type":"choice","criteria":{"a":"A","b":"B"}}), true),
        (json!({"type":"choice","criteria":{"a":"A"}}), false),
        (json!({"type":"choice","criteria":{"":"A","b":"B"}}), false),
        (
            json!({"type":"choice","criteria":{"a":null,"b":"B"}}),
            false,
        ),
        (json!({"type":"score","criteria":["low"]}), true),
        (json!({"type":"score","criteria":[]}), false),
        (json!({"type":"score","criteria":[""]}), false),
        (json!({"type":"box","instructions":"find"}), false),
    ];
    for (question, expected) in cases {
        let mut req = request();
        req["questions"]["answer"] = question.clone();
        assert_eq!(valid(req), expected, "{question}");
    }
    let mut req = request();
    req["model"] = json!("typesafe/jev-1.14");
    req["questions"]["answer"] = json!({"type":"box","instructions":"find"});
    assert!(valid(req.clone()));
    req["questions"]["answer"]["instructions"] = json!("");
    assert!(!valid(req.clone()));
    req["model"] = json!("openai/x");
    req["questions"]["answer"]["instructions"] = json!("find");
    assert!(!valid(req));
}

#[test]
fn assets_require_valid_data_and_exact_reference() {
    let mut req = request();
    req["assets"] = json!({"asset-1":{"format":"png","data_base64":"AQID"}});
    assert!(!valid(req.clone()));
    req["state"] = json!("asset-1");
    assert!(valid(req.clone()));
    req["state"] = json!("prefix asset-1 suffix");
    assert!(!valid(req.clone()));
    req["state"] = json!("asset-1");
    for (format, data) in [("gif", "AQID"), ("png", ""), ("jpg", "not base64!")] {
        req["assets"]["asset-1"] = json!({"format":format,"data_base64":data});
        assert!(!valid(req.clone()));
    }
}

#[test]
fn asset_references_are_counted_only_in_supported_locations() {
    let locations = [
        json!({"type":"noul", "instructions":"asset-1"}),
        json!({"type":"noul", "criteria":{"true":"asset-1", "false":"no"}}),
        json!({"type":"choice", "criteria":{"a":"asset-1", "b":"other"}}),
        json!({"type":"score", "criteria":["asset-1"]}),
    ];
    for question in locations {
        let mut req = request();
        req["assets"] = json!({"asset-1":{"format":"png","data_base64":"AQID"}});
        req["questions"]["answer"] = question;
        assert!(valid(req));
    }
    let mut req = request();
    req["assets"] = json!({"asset-1":{"format":"png","data_base64":"AQID"}});
    req["state"] = json!([{"type":"image_url","image_url":{"url":"asset-1"}}]);
    assert!(valid(req.clone()));
    req["state"] = json!("context");
    for field in ["provider", "trace"] {
        let mut candidate = req.clone();
        candidate[field] = json!({"value":"asset-1"});
        assert!(!valid(candidate), "{field} must not count as a reference");
    }
    req["model"] = json!("openai/x");
    req["state"] = json!("asset-1");
    req["questions"]["answer"]["instructions"] = json!("prefix asset-1 suffix");
    assert!(valid(req));
}

#[test]
fn perplexity_alias_enforces_reference_and_nested_image_rules() {
    let mut req = request();
    req["model"] = json!("~perplexity/pplx-decider-latest");
    let parsed: DecisionsRequest = serde_json::from_value(req.clone()).unwrap();
    assert_eq!(validate_request(&parsed), Ok(ModelFamily::Perplexity));
    req["assets"] = json!({"asset-1":{"format":"png","data_base64":"AQID"}});
    req["state"] = json!("asset-1");
    req["questions"]["answer"]["instructions"] = json!("prefix asset-1 suffix");
    assert!(valid(req));

    let image = json!({"type":"image_url","image_url":{"url":"https://example.test/image.png"}});
    for question in [
        json!({"type":"noul","instructions": image.clone()}),
        json!({"type":"noul","criteria":{"true":image.clone(),"false":"no"}}),
        json!({"type":"choice","criteria":{"a":image.clone(),"b":"other"}}),
        json!({"type":"score","criteria":[image.clone()]}),
    ] {
        let mut candidate = request();
        candidate["model"] = json!("~perplexity/pplx-decider-latest");
        candidate["questions"]["answer"] = question;
        assert!(!valid(candidate.clone()));
        candidate["model"] = json!("openai/x");
        assert!(valid(candidate));
    }
}

#[test]
fn body_and_provider_size_limits_are_enforced() {
    let mut req = request();
    req["provider"] = json!("x".repeat(1024 * 1024 - 2));
    assert!(valid(req.clone()));
    req["provider"] = json!("x".repeat(1024 * 1024 - 1));
    let parsed: DecisionsRequest = serde_json::from_value(req).unwrap();
    assert_eq!(validate_request(&parsed), Err(RequestViolation::TooLarge));

    let mut req = request();
    req["state"] = json!("asset-1");
    req["assets"] = json!({"asset-1":{"format":"png","data_base64":"A".repeat(32 * 1024 * 1024)}});
    let parsed: DecisionsRequest = serde_json::from_value(req).unwrap();
    assert_eq!(validate_request(&parsed), Err(RequestViolation::TooLarge));
}

#[test]
fn nested_images_and_optional_string_limits() {
    let mut req = request();
    req["state"] = json!(["context", {"type":"image_url","image_url":{"url":"https://example.test/image.png"}}]);
    assert!(valid(req.clone()));
    req["state"] =
        json!({"nested":{"type":"image_url","image_url":{"url":"https://example.test/image.png"}}});
    assert!(!valid(req));
    for field in ["session_id", "user"] {
        let mut req = request();
        req[field] = json!("x".repeat(257));
        assert!(!valid(req));
    }
}

#[test]
fn duplicate_request_map_keys_are_rejected() {
    let source = r#"{"model":"x","state":"x","questions":{"a":{"type":"noul","instructions":"classify"},"a":{"type":"noul","instructions":"classify"}}}"#;
    assert!(serde_json::from_str::<DecisionsRequest>(source).is_err());
}

proptest! {
    #[test]
    fn instruction_depth_boundary(depth in 64usize..=65) {
        let mut nested = json!("value");
        for _ in 1..depth { nested = json!([nested]); }
        let mut req = request();
        req["questions"]["answer"]["instructions"] = nested;
        prop_assert_eq!(valid(req), depth == 64);
    }
    #[test]
    fn state_and_criteria_depth_boundary(depth in 64usize..=65) {
        let mut nested = json!("value");
        for _ in 1..depth { nested = json!([nested]); }
        let mut req = request();
        req["questions"]["answer"] = json!({"type":"score", "criteria":[nested.clone()]});
        prop_assert_eq!(valid(req), depth == 64);

        let mut state_nested = json!("value");
        for _ in 2..depth { state_nested = json!([state_nested]); }
        let mut req = request();
        req["state"] = json!({"root":state_nested});
        prop_assert_eq!(valid(req), depth == 64);
    }
}

#[test]
fn exact_asset_references_do_not_turn_prose_into_references() {
    let mut req = request();
    req["assets"] = json!({"a":{"format":"png","data_base64":"AQID"}});
    for state in [
        json!(["a", "ordinary prose"]),
        json!({"ref":"a", "text":"ordinary prose"}),
    ] {
        req["state"] = state;
        req["questions"]["answer"]["instructions"] = json!("ordinary prose");
        assert!(valid(req.clone()));
    }
    req["state"] = json!("ordinary prose");
    assert!(!valid(req.clone()));
    req["questions"]["answer"]["instructions"] = json!("a");
    assert!(valid(req));
}

#[test]
fn unknown_request_question_and_asset_fields_are_rejected() {
    let mut top = request();
    top["unknown"] = json!(true);
    let mut question = request();
    question["questions"]["answer"]["unknown"] = json!(true);
    let mut asset = request();
    asset["assets"] = json!({"a":{"format":"png","data_base64":"AQID","unknown":true}});
    for candidate in [top, question, asset] {
        assert!(serde_json::from_value::<DecisionsRequest>(candidate).is_err());
    }
}

#[test]
fn noul_rejects_blank_instructions_and_null_criteria() {
    for question in [
        json!({"type":"noul", "instructions":""}),
        json!({"type":"noul", "instructions":"  \t"}),
        json!({"type":"noul", "instructions":"valid", "criteria":{"true":null,"false":"no"}}),
        json!({"type":"noul", "criteria":{"true":"yes","false":null}}),
    ] {
        let mut req = request();
        req["questions"]["answer"] = question;
        assert!(!valid(req));
    }
}
