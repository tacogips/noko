use noko_registry::gqlprovider::{
    WebOperation, authorize_web,
    retain::{RetainContext, placeholder, verify},
};
use serde_json::json;

#[test]
fn retain_handles_bind_context_and_reject_legacy_name() {
    let context = RetainContext {
        principal_id: "user",
        origin_id: "origin",
        revision: "revision",
    };
    let value = json!({"secret": "value"});
    let handle = placeholder(b"key", &context, "/nodes/0/secret", &value).unwrap();
    assert_eq!(
        handle["$nokoRetain"],
        "ovk_GjIIJym0T-VXL-ItDC7Z--qMpEMNN5u63EKFl3I"
    );
    assert!(verify(b"key", &context, "/nodes/0/secret", &value, &handle).is_ok());
    let legacy = json!({"$rielaRetain": handle["$nokoRetain"]});
    assert!(verify(b"key", &context, "/nodes/0/secret", &value, &legacy).is_err());
    assert!(verify(b"key", &context, "/nodes/1/secret", &value, &handle).is_err());
    assert!(verify(b"other", &context, "/nodes/0/secret", &value, &handle).is_err());
    assert!(
        verify(
            b"key",
            &context,
            "/nodes/0/secret",
            &json!("changed"),
            &handle
        )
        .is_err()
    );
    assert!(
        verify(
            b"key",
            &context,
            "/nodes/0/secret",
            &value,
            &json!({"$nokoRetain": "invalid"})
        )
        .is_err()
    );
}

#[test]
fn web_principal_guard_rejects_unsafe_requests() {
    assert!(authorize_web(WebOperation::Read, true, Some("origin"), None, None).is_ok());
    assert!(
        authorize_web(
            WebOperation::Update,
            true,
            Some("origin"),
            Some(b"{}"),
            Some("revision")
        )
        .is_ok()
    );
    assert!(
        authorize_web(
            WebOperation::Update,
            true,
            Some("origin"),
            None,
            Some("revision")
        )
        .is_err()
    );
    assert!(
        authorize_web(
            WebOperation::Update,
            true,
            Some("origin"),
            Some(b"{}"),
            None
        )
        .is_err()
    );
    assert!(authorize_web(WebOperation::Read, false, Some("origin"), None, None).is_err());
    assert!(authorize_web(WebOperation::Consolidate, true, Some("origin"), None, None).is_err());
    assert!(
        authorize_web(
            WebOperation::Update,
            true,
            Some("origin"),
            Some(&vec![0; 512 * 1024 + 1]),
            Some("revision")
        )
        .is_err()
    );
}

#[test]
fn projection_rebinds_transitions_and_rejects_ambiguous_identity() {
    use noko_registry::gqlprovider::projection::{expand, project};
    let ctx = RetainContext {
        principal_id: "ask",
        origin_id: "origin",
        revision: "revision",
    };
    let redactor = noko_redact::Redactor::new();
    let current = json!({"steps":[{"id":"s", "transitions":[
        {"toStepId":"one", "predicate":"secret-one"},
        {"toStepId":"two", "predicate":"secret-two"}
    ]}]});
    let mut submitted = project(b"key", &ctx, &current, true, &redactor).unwrap();
    submitted["steps"][0]["transitions"]
        .as_array_mut()
        .unwrap()
        .swap(0, 1);
    let expanded = expand(b"key", &ctx, &current, &submitted).unwrap();
    assert_eq!(
        expanded["steps"][0]["transitions"][0]["predicate"],
        "secret-two"
    );
    submitted["steps"][0]["transitions"][0]["toStepId"] = "one".into();
    assert!(expand(b"key", &ctx, &current, &submitted).is_err());
    let duplicate = json!({"nodes":[{"id":"a","prompt":"secret"},{"id":"a","prompt":"secret"}]});
    let duplicate_projection = project(b"key", &ctx, &duplicate, true, &redactor).unwrap();
    assert!(expand(b"key", &ctx, &duplicate, &duplicate_projection).is_err());
    let wrong_origin = RetainContext {
        origin_id: "other",
        ..ctx
    };
    assert!(expand(b"key", &wrong_origin, &current, &submitted).is_err());
}
