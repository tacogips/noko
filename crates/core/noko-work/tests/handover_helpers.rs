use noko_redact::Redactor;
use noko_work::handover::{
    builder::{PACKET_MAX_BYTES, bounded_packet_bytes, prepare_variables, remaining_steps},
    model::{HandoverContract, HandoverPacket},
    redact::RedactionRules,
};
use noko_workflow::model::{StepId, Transition, TransitionTarget, WorkflowGraph};
use serde_json::{Map, json};

#[test]
fn redacts_before_truncating_and_preserves_graphemes() {
    let secret = "abcdefghijklmnopqrst";
    let rules = RedactionRules::new(Redactor::new(), [("TOKEN".to_owned(), secret.to_owned())]);
    let excerpt = rules.redact_excerpt(
        &format!("{}{secret}{}", "a".repeat(4090), "z".repeat(100)),
        4096,
    );
    assert!(excerpt.len() <= 4096);
    assert!(excerpt.contains("<redacted:TOKEN>"));
    assert!(!excerpt.contains(secret));
    let combining = rules.redact_excerpt("ab\u{301}c", 2);
    assert_eq!(combining, "a");
    let joined_emoji = rules.redact_excerpt("x👩‍💻y", 7);
    assert_eq!(joined_emoji, "x");
}

#[test]
fn overlapping_values_and_sensitive_json_fields_are_scrubbed() {
    let rules = RedactionRules::new(
        Redactor::new(),
        [
            ("SHORT".into(), "abcd".into()),
            ("LONG".into(), "bcdef".into()),
        ],
    );
    let redacted = rules.redact_text("abcdef");
    assert!(!redacted.contains("abcd"));
    assert!(!redacted.contains("bcdef"));
    assert!(redacted.contains("<redacted:LONG>"));
    assert_eq!(
        rules.redact_json(&json!({"password": "private", "detail": "bcdef"})),
        json!({"password": "<redacted:password>", "detail": "<redacted:LONG>"})
    );
}

#[test]
fn digest_excludes_sink_refs_and_detects_packet_changes() {
    let mut packet = HandoverPacket::new(HandoverContract {
        guard_policy: json!({"limit": 2}),
        properties: Map::new(),
    });
    packet.properties.insert("summary".into(), json!("first"));
    let sealed = packet.sealed().unwrap();
    assert_eq!(sealed.digest.len(), 64);
    let mut published = sealed.clone();
    published
        .sinks
        .push(json!({"kind":"file", "path":"relative"}));
    assert_eq!(
        sealed.canonical_digest().unwrap(),
        published.canonical_digest().unwrap()
    );
    published
        .properties
        .insert("summary".into(), json!("modified"));
    assert_ne!(sealed.digest, published.canonical_digest().unwrap());
    published
        .properties
        .insert("digest".into(), json!("shadow"));
    assert!(published.canonical_digest().is_err());
}

fn local(from: &StepId, to: &StepId) -> Transition {
    Transition {
        from_step_id: from.clone(),
        target: TransitionTarget::Local {
            to_step_id: to.clone(),
            condition: None,
            label: None,
        },
    }
}

#[test]
fn packet_preparation_strips_reserved_variables_and_traverses_breadth_first() {
    let variables = json!({"handover": 1, "nokoTask": 2, "rielaTask": 3, "_nokoHistoryContract": "new", "_rielaHistoryContract": "old", "value": 5});
    let (clean, history) = prepare_variables(variables.as_object().unwrap());
    for key in ["handover", "nokoTask"] {
        assert!(!clean.contains_key(key));
    }
    assert_eq!(history, Some(json!("new")));
    assert_eq!(clean.get("value"), Some(&json!(5)));
    assert_eq!(clean.get("rielaTask"), Some(&json!(3)));
    assert_eq!(clean.get("_rielaHistoryContract"), Some(&json!("old")));
    let legacy_only = json!({"_rielaHistoryContract": "old"});
    let (clean, history) = prepare_variables(legacy_only.as_object().unwrap());
    assert_eq!(history, None);
    assert_eq!(clean.get("_rielaHistoryContract"), Some(&json!("old")));
    let steps: Vec<_> = ["a", "b", "c", "d"]
        .iter()
        .map(|name| StepId::new(*name).unwrap())
        .collect();
    let graph = WorkflowGraph {
        steps: steps.clone(),
        transitions: vec![
            local(&steps[0], &steps[1]),
            local(&steps[0], &steps[2]),
            local(&steps[1], &steps[3]),
            local(&steps[3], &steps[0]),
        ],
    };
    assert_eq!(remaining_steps(&graph, &steps[0]), steps);
}

#[test]
fn packet_size_cap_is_inclusive() {
    assert!(bounded_packet_bytes(&"x".repeat(PACKET_MAX_BYTES - 2)).is_ok());
    assert!(bounded_packet_bytes(&"x".repeat(PACKET_MAX_BYTES - 1)).is_err());
}
