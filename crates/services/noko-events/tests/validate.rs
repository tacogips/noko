use noko_events::{EventConfig, EventRule, EventSourceSpec, OverlapPolicy, validate::validate};
fn cron(id: &str) -> EventSourceSpec {
    EventSourceSpec::Cron {
        id: id.into(),
        schedule: "* * * * * *".into(),
        paused: false,
        overlap_policy: OverlapPolicy::Skip,
    }
}
#[test]
fn rejects_duplicate_ids() {
    let config = EventConfig {
        event_root: None,
        read_only: false,
        sources: vec![cron("a"), cron("a")],
        ..Default::default()
    };
    assert!(validate(config).is_err());
}
#[test]
fn accepts_distinct_ids_after_encoding() {
    // Percent encoding is injective for UTF-8 source IDs, so distinct IDs do not collide.
    let config = EventConfig {
        event_root: None,
        read_only: false,
        sources: vec![cron("a/b"), cron("a%2Fb")],
        ..Default::default()
    };
    assert!(validate(config).is_ok());
}
#[test]
fn rejects_lowercase_env_name() {
    let config = EventConfig {
        event_root: None,
        read_only: false,
        env_names: vec!["bad_NAME".into()],
        ..Default::default()
    };
    assert!(validate(config).is_err());
}
#[test]
fn overlap_policy_only_on_cron() {
    for key in ["overlap_policy", "overlapPolicy"] {
        let raw = format!(r#"{{"kind":"webhook","id":"x","{key}":"skip"}}"#);
        let source = serde_json::from_str::<EventSourceSpec>(&raw).unwrap();
        let errors = validate(EventConfig {
            event_root: None,
            read_only: false,
            sources: vec![source],
            ..Default::default()
        })
        .unwrap_err();
        assert!(
            errors
                .iter()
                .any(|error| error.message.contains("overlapPolicy"))
        );
    }
    let cron = r#"{"kind":"cron","id":"x","schedule":"* * * * * *","overlapPolicy":"queue"}"#;
    assert!(serde_json::from_str::<EventSourceSpec>(cron).is_ok());
}
#[test]
fn rejects_unresolved_template() {
    let config = EventConfig {
        event_root: None,
        read_only: false,
        sources: vec![cron("a")],
        rules: vec![EventRule {
            id: "r".into(),
            source: "a".into(),
            workflow: "w".into(),
            input_template: serde_json::json!("{{missing}}"),
        }],
        ..Default::default()
    };
    assert!(validate(config).is_err());
}
#[test]
fn rejects_chat_sdk_and_custom() {
    for source in [
        EventSourceSpec::ChatSdk {
            id: "a".into(),
            overlap_policy: None,
        },
        EventSourceSpec::Custom {
            id: "b".into(),
            overlap_policy: None,
        },
    ] {
        let config = EventConfig {
            event_root: None,
            read_only: false,
            sources: vec![source],
            ..Default::default()
        };
        assert!(
            validate(config)
                .unwrap_err()
                .iter()
                .any(|e| e.message.contains("unsupported source kind"))
        );
    }
}

#[test]
fn accepts_template_namespaces_and_legacy_aliases() {
    let config = EventConfig {
        event_root: None,
        read_only: false,
        sources: vec![cron("a")],
        rules: vec![EventRule {
            id: "r".into(),
            source: "a".into(),
            workflow: "w".into(),
            input_template: serde_json::json!(["{{source.id}}", "{{binding.name}}"]),
        }],
        ..Default::default()
    };
    assert!(validate(config).is_ok());
    for kind in ["discord-gateway", "slack-gateway", "telegram-gateway"] {
        assert!(
            serde_json::from_value::<EventSourceSpec>(serde_json::json!({"kind":kind,"id":"a"}))
                .is_ok()
        );
    }
}
#[test]
fn envelope_size_boundary() {
    use noko_events::{
        EventEnvelope,
        validate::{MAX_ENVELOPE_BYTES, validate_envelope},
    };
    let mut e = EventEnvelope {
        source_id: "a".into(),
        event_id: "b".into(),
        occurred_at: 0,
        payload: serde_json::json!(""),
    };
    let empty = serde_json::to_vec(&e).unwrap().len();
    e.payload = serde_json::json!("x".repeat(MAX_ENVELOPE_BYTES - empty));
    assert_eq!(serde_json::to_vec(&e).unwrap().len(), MAX_ENVELOPE_BYTES);
    assert!(validate_envelope(&e).is_ok());
    e.payload = serde_json::json!("x".repeat(MAX_ENVELOPE_BYTES - empty + 1));
    assert!(validate_envelope(&e).is_err());
}
