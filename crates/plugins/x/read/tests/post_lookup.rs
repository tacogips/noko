//! SDK validation for exact-ID post lookup.

use std::time::Duration;

use noko_plugin_x_read::sdk_reader::{ProviderFailure, plan_post_lookup};
use serde_json::{Value, json};

#[test]
fn literal_and_structured_lookup_have_the_same_typed_policy_and_id_order() {
    let declared = Duration::from_secs(30);
    let remaining = Duration::from_millis(950);
    let structured = json!({
        "operation":"posts",
        "arguments":{"ids":["901",902,"901","903"]},
        "providerFailure":"output",
    });
    let literal = json!({
        "queryTemplate":r#"{ batch: posts(ids:["901",902,"901","903"]) {
            lookupAvailability { postId status reason }
        } }"#,
        "providerFailure":"output",
    });
    let first = plan_post_lookup(&structured, declared, remaining)
        .unwrap()
        .unwrap();
    let second = plan_post_lookup(&literal, declared, remaining)
        .unwrap()
        .unwrap();
    assert_eq!(first, second);
    assert_eq!(first.request.ids(), ["901", "902", "903"]);
    assert_eq!(
        first.request.request_target(),
        "/2/tweets?ids=901%2C902%2C903"
    );
    assert_eq!(first.policy.timeout, remaining);
    assert_eq!(first.policy.retries, 0);
    assert_eq!(first.policy.provider_failure, ProviderFailure::Output);
}

#[test]
fn rejects_invalid_list_bounds_types_and_other_lookup_options() {
    for ids in [
        json!([]),
        json!(["12345678901234567890"]),
        json!([null]),
        json!([false]),
        json!([1.25]),
        json!([-1]),
        json!(["123,456"]),
        json!([" 123"]),
        json!(vec!["123"; 101]),
        json!("123"),
        Value::Null,
    ] {
        let config = json!({"operation":"posts", "arguments":{"ids":ids}});
        assert!(plan_post_lookup(&config, Duration::from_secs(1), Duration::from_secs(1)).is_err());
    }
    let config = json!({"operation":"posts", "arguments":{"ids":["123"],"includePromoted":true}});
    assert!(plan_post_lookup(&config, Duration::from_secs(1), Duration::from_secs(1)).is_err());
    let config =
        json!({"queryTemplate": r#"{ posts(ids: ["123"]) { lookupAvailability { detail } } }"#});
    assert!(plan_post_lookup(&config, Duration::from_secs(1), Duration::from_secs(1)).is_err());
}
