use noko_memory::integration::{
    MemoryDeclarationInput, MemoryOutboxOutcome, MemoryRecordContext, build_inbox_record,
    build_outbox_record, effective_node_memories, is_memory_plugin_excluded, sanitize_memory_value,
};
use serde_json::{Value, json};

#[test]
fn declarations_merge_in_order_and_only_fill_missing_values() {
    let high = [MemoryDeclarationInput {
        id: "a".into(),
        description: Some(String::new()),
        default_limit: Some(0),
        ..Default::default()
    }];
    let next = [
        MemoryDeclarationInput {
            id: "b".into(),
            ..Default::default()
        },
        MemoryDeclarationInput {
            id: "a".into(),
            description: Some("lower".into()),
            purpose: Some("purpose".into()),
            data_schema: Some(json!(null)),
            ..Default::default()
        },
    ];
    let third = [MemoryDeclarationInput {
        id: "a".into(),
        purpose: Some("ignored".into()),
        scope: Some("local".into()),
        default_limit: Some(5),
        ..Default::default()
    }];
    let low = [MemoryDeclarationInput {
        id: "a".into(),
        data_schema: Some(json!({"type": "object"})),
        history_retention: Some(json!(3)),
        ..Default::default()
    }];
    let merged = effective_node_memories([&high, &next, &third, &low]);
    assert_eq!(
        merged.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(),
        ["a", "b"]
    );
    assert_eq!(merged[0].description.as_deref(), Some(""));
    assert_eq!(merged[0].purpose.as_deref(), Some("purpose"));
    assert_eq!(merged[0].data_schema, Some(Value::Null));
    assert_eq!(merged[0].scope.as_deref(), Some("local"));
    assert_eq!(merged[0].default_limit, Some(0));
    assert_eq!(merged[0].history_retention, Some(json!(3)));
}

#[test]
fn excludes_each_memory_plugin_with_supported_prefixes() {
    let names = [
        "chat-persona-memory-read",
        "chat-persona-memory-write",
        "memory-save",
        "memory-update",
        "memory-load",
        "memory-search",
    ];
    for name in names {
        for prefix in ["", "noko/", "vemna/", "riela/"] {
            assert!(is_memory_plugin_excluded(&format!("{prefix}{name}")));
        }
    }
    assert!(!is_memory_plugin_excluded("other/memory-save"));
    assert!(!is_memory_plugin_excluded("noko/memory-save-extra"));
}

#[test]
fn sanitization_bounds_unicode_arrays_and_depth() {
    let text = format!("{}x", "界".repeat(2_000));
    let input = json!({"text": text, "array": (0..25).collect::<Vec<_>>(),
        "deep": [[[[[[["hidden"]]]]]]]});
    let result = sanitize_memory_value(&input);
    assert_eq!(result["text"], json!("界".repeat(2_000)));
    assert_eq!(result["array"], json!((0..20).collect::<Vec<_>>()));
    assert_eq!(result["deep"][0][0][0][0][0], Value::Null);
}

#[test]
fn records_include_linkage_and_sanitized_outcomes() {
    let context = MemoryRecordContext {
        workflow_id: "workflow".into(),
        session_id: "session".into(),
        step_id: "step".into(),
        node_id: "node".into(),
        execution_index: 2,
    };
    let inbox = build_inbox_record(&context, &json!({"message": "hello"}));
    assert_eq!(
        inbox,
        json!({"source": "riela-node-manager", "direction": "inbox",
        "workflowId": "workflow", "sessionId": "session", "stepId": "step",
        "nodeId": "node", "executionIndex": 2, "input": {"message": "hello"}})
    );
    let success = build_outbox_record(
        &context,
        &MemoryOutboxOutcome::Succeeded {
            output: json!("界".repeat(2_001)),
            execution_id: "execution".into(),
            status: "completed".into(),
            published_messages: json!(["message"]),
            when: json!("now"),
            is_root_output: true,
        },
    );
    assert_eq!(success["direction"], "outbox");
    assert_eq!(success["output"], json!("界".repeat(2_000)));
    assert_eq!(success["executionId"], "execution");
    assert_eq!(success["status"], "completed");
    assert_eq!(success["publishedMessages"], json!(["message"]));
    assert_eq!(success["when"], "now");
    assert_eq!(success["isRootOutput"], true);
    let failure = build_outbox_record(
        &context,
        &MemoryOutboxOutcome::Failed {
            failure_reason: "failed reason".into(),
        },
    );
    assert_eq!(failure["output"], Value::Null);
    assert_eq!(failure["status"], "failed");
    assert_eq!(failure["failureReason"], "failed reason");
}
