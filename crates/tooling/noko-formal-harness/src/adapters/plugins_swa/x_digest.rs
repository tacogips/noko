use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.SocialWebApple.XDigest",
        function: "retainedSources",
        kind: AdapterKind::Relational {
            call: retained_sources,
            relation: source_projection,
            why: "Compare the validated topic's source ID projection; inputs have unique, nonempty IDs.",
        },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.XDigest",
        function: "retainedTopics",
        kind: AdapterKind::Relational {
            call: retained_topics,
            relation: topic_projection,
            why: "Compare validated topic source IDs, omitting Rust's reconstructed metadata; equal view counts preserve topic order.",
        },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.XDigest",
        function: "shouldSend",
        kind: AdapterKind::Relational {
            call: should_send,
            relation: send_projection,
            why: "For a nonblank reconstructed reply, compare the summary delivery flag with the model's topic gate; topic source IDs are unique and selected.",
        },
    },
    AdapterEntry {
        module: "Plugins.SocialWebApple.XDigest",
        function: "settledCursor",
        kind: AdapterKind::Relational {
            call: settled_cursor,
            relation: cursor_projection,
            why: "Observe a real private temporary state file after accepted or rejected publication; cursors are valid post IDs.",
        },
    },
];

fn run(selected: &Value, topics: &Value) -> Result<Value, AdapterError> {
    let selected = selected
        .as_array()
        .ok_or_else(|| AdapterError::Decode("selected must be an array".into()))?;
    let topics = topics
        .as_array()
        .ok_or_else(|| AdapterError::Decode("topics must be an array".into()))?;
    let posts: Vec<_> = selected.iter().map(|id| json!({"id": id})).collect();
    let proposals: Vec<_> = topics
        .iter()
        .map(|ids| json!({"sourcePostIds": ids}))
        .collect();
    let input = json!({"upstream":[{"output":{"payload":{"fetchWindow":{},"selectedPosts":posts,"maxFetchedPostId":"1"}}},{"output":{"payload":{"topicDigests":proposals,"shouldSendTelegram":true}}}]});
    noko_plugin_x_read::digest::validate_summary_output(&input)
        .map_err(|e| AdapterError::Rust(e.to_string()))
}
fn retained_sources(args: &Value) -> Result<Value, AdapterError> {
    run(&args["selected"], &json!([args["proposed"]]))
}
fn retained_topics(args: &Value) -> Result<Value, AdapterError> {
    run(&args["selected"], &args["topics"])
}
fn should_send(args: &Value) -> Result<Value, AdapterError> {
    if args["nonblankReply"] != true {
        return Err(AdapterError::Domain(
            "requires a nonblank reconstructed reply".into(),
        ));
    }
    let topics = args["topics"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("topics must be an array".into()))?;
    let selected: Vec<_> = topics
        .iter()
        .filter_map(Value::as_array)
        .flatten()
        .cloned()
        .collect();
    run(&json!(selected), &args["topics"])
}
fn send_projection(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual.get("shouldSendTelegram") == Some(expected)
}
fn topic_ids(actual: &Value) -> Option<Vec<Value>> {
    Some(
        actual
            .get("topicDigests")?
            .as_array()?
            .iter()
            .map(|topic| topic["sourcePostIds"].clone())
            .collect(),
    )
}
fn source_projection(_: &Value, actual: &Value, expected: &Value) -> bool {
    let Some(topics) = topic_ids(actual) else {
        return false;
    };
    match topics.as_slice() {
        [] => expected == &json!([]),
        [ids] => ids == expected,
        _ => false,
    }
}
fn topic_projection(_: &Value, actual: &Value, expected: &Value) -> bool {
    topic_ids(actual).is_some_and(|ids| json!(ids) == *expected)
}

fn settled_cursor(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_x_core::env::EnvMap;
    use noko_plugin_x_read::digest::state::{
        DigestStateContext, persist_state_checked, read_state,
    };
    use tokio_util::sync::CancellationToken;

    let previous = args["previous"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("previous must be a string".into()))?;
    let candidate = args["candidate"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("candidate must be a string".into()))?;
    let published = args["published"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("published must be a bool".into()))?;
    let valid = |id: &str| id.len() <= 32 && id.bytes().all(|b| b.is_ascii_digit());
    if !valid(previous) || !valid(candidate) {
        return Err(AdapterError::Domain(
            "cursor must be an empty or valid post ID".into(),
        ));
    }
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = temp
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let config = json!({});
    let input = json!({"accountUsername":"fixture", "stateFile":"state.json"});
    let env = EnvMap::new();
    let context = DigestStateContext {
        state_root: Some(&root),
        working_directory: None,
        artifact_directory: None,
        config: &config,
        workflow_input: &input,
        workflow_id: Some("fixture"),
        env: &env,
    };
    let cancel = CancellationToken::new();
    let now = chrono::Utc::now();
    let payload =
        |cursor: &str| json!({"upstream":[{"output":{"payload":{"maxFetchedPostId":cursor}}}]});
    if !previous.is_empty() {
        persist_state_checked(&context, &payload(previous), now, &cancel, |_| true)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let result = persist_state_checked(&context, &payload(candidate), now, &cancel, |_| published);
    if published && result.is_err() {
        return Err(AdapterError::Rust("accepted publication failed".into()));
    }
    let observed =
        read_state(&context, now, &cancel).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(observed["sinceId"].clone())
}

fn cursor_projection(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

#[cfg(test)]
mod tests {
    #[test]
    fn settled_cursor_observes_publication_boundary() {
        for (candidate, published, expected) in [
            ("456", true, "456"),
            ("456", false, "123"),
            ("", true, "123"),
        ] {
            let input =
                serde_json::json!({"previous":"123", "candidate":candidate, "published":published});
            assert_eq!(
                super::settled_cursor(&input).expect("state round trip"),
                expected
            );
        }
    }

    #[test]
    fn replay_x_digest() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.XDigest.jsonl");
        crate::vectors::replay_vectors(&path).expect("XDigest vectors must replay");
    }
}
