use noko_plugin_resend_write::validate_payload;

const EMAIL: &str = r#"{"from":"sender@example.invalid","to":["recipient@example.invalid"],"subject":"Subject","text":"body","headers":{"X-Mixed-Case":"value"},"futureField":{"KeepCase":true}}"#;

#[test]
fn template_email_subject_and_content_exemptions() {
    let template = r#"{"from":"sender@example.invalid","to":"recipient@example.invalid","template":{"id":"welcome"}}"#;
    assert!(validate_payload("emails send", template).is_ok());
    assert!(validate_payload("emails batch", &format!("[{template}]")).is_ok());

    for body in [
        r#"{"from":"sender@example.invalid","to":"recipient@example.invalid","template":null}"#,
        r#"{"from":"sender@example.invalid","to":"recipient@example.invalid","text":"body"}"#,
        r#"{"from":"sender@example.invalid","to":"recipient@example.invalid","subject":"Subject","template":null}"#,
        r#"{"from":"sender@example.invalid","to":"recipient@example.invalid","subject":"bad\r\nheader","template":{"id":"welcome"}}"#,
    ] {
        assert!(validate_payload("emails send", body).is_err(), "{body}");
        assert!(
            validate_payload("emails batch", &format!("[{body}]")).is_err(),
            "{body}"
        );
    }
}

#[test]
fn validates_email_batch_limits_and_required_fields() {
    assert!(validate_payload("emails send", EMAIL).is_ok());
    assert!(
        validate_payload(
            "emails send",
            r#"{"from":"sender@example.invalid","to":["recipient@example.invalid"],"text":"body"}"#
        )
        .is_err()
    );
    assert!(validate_payload("emails batch", "[]").is_err());
    for (count, valid) in [(1, true), (100, true), (101, false)] {
        let batch = format!("[{}]", vec![EMAIL; count].join(","));
        assert_eq!(validate_payload("emails batch", &batch).is_ok(), valid);
    }
    let email: serde_json::Value = serde_json::from_str(EMAIL).unwrap();
    for (count, valid) in [(0, false), (1, true), (50, true), (51, false)] {
        let mut payload = email.clone();
        payload["to"] = serde_json::json!(vec!["recipient@example.invalid"; count]);
        assert_eq!(
            validate_payload("emails send", &payload.to_string()).is_ok(),
            valid
        );
    }
}

#[test]
fn typed_maps_and_unknown_fields_are_accepted() {
    for (operation, body) in [
        (
            "broadcasts create",
            r#"{"headers":{"X-Mixed":"a"},"variables":{"CamelCase":1},"Future":true}"#,
        ),
        (
            "contacts update",
            r#"{"properties":{"MixedCase":2},"Future":true}"#,
        ),
        (
            "contact-properties create",
            r#"{"key":"abc","Future":true}"#,
        ),
        (
            "automations update",
            r#"{"config":{"MixedCase":2},"Future":true}"#,
        ),
    ] {
        assert!(validate_payload(operation, body).is_ok(), "{operation}");
    }
    assert!(validate_payload("contacts update", r#"{"properties":[]}"#).is_err());
    assert!(validate_payload("automations update", r#"{"config":42}"#).is_err());
}

#[test]
fn raw_response_retains_json_text() {
    let input = "{ \"MixedCase\": 1, \"next\": [ 2 ] }";
    assert_eq!(
        noko_plugin_resend_write::raw_response(input).unwrap().get(),
        input
    );
}
