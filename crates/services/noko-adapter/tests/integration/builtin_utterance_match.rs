use noko_adapter::workflow_plugin::{BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::{
    model::{PluginId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("unused".into()))
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        Err(AdapterError("unused".into()))
    }
}

async fn execute(
    config: Value,
    input: Value,
    version: Option<&str>,
    workflow: bool,
) -> Result<Value, AdapterError> {
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: "/unused".into(),
        owner_home: "/unused".into(),
        worker_executable: "/unused".into(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Ports,
        builtins: &Ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/utterance-match").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let authored = PluginAuthoredContext {
        version,
        config: config.as_object(),
    };
    let output = if workflow {
        adapter
            .execute_for_workflow(
                &target,
                &request,
                authored,
                &WorkflowId::new("test").unwrap(),
            )
            .await?
    } else {
        adapter
            .execute_authored(&target, &request, authored)
            .await?
    };
    Ok(output.output)
}

#[tokio::test]
async fn japanese_equivalents_longest_prefix_and_ordered_intents() {
    for text in [
        "ﾈｴ ﾘｴﾗ、エアコンを消して！",
        "ねえ、リエラ、エアコンを消して！",
        "ネエリエラ、エアコンを消して！",
    ] {
        let output = execute(
            json!({"options": {"text": text, "wakePhrases": ["ねえ", "ねえリエラ"], "intents": [
            {"id":"first", "patterns":["エアコン(を)?(消|け)して"]},
            {"id":"second", "patterns":["消して"]},
            {"id":"other", "patterns":["電気"]}
        ]}, "context":{"origin":"test"}}),
            json!({}),
            Some("1"),
            true,
        )
        .await
        .unwrap();
        assert_eq!(output["payload"]["utterance"]["wakePhrase"], "ねえリエラ");
        assert_eq!(
            output["payload"]["utterance"]["command"],
            "エアコンを消して"
        );
        assert_eq!(
            output["payload"]["utterance"]["normalizedCommand"],
            "えあこんを消して"
        );
        assert_eq!(
            output["payload"]["utterance"]["intents"],
            json!(["first", "second"])
        );
        assert_eq!(output["payload"]["utterance"]["intent"], "first");
        assert_eq!(output["payload"]["context"], json!({"origin":"test"}));
        assert_eq!(
            output["when"],
            json!({"always":true,"wake":true,"no_wake":false,"intent":true,"freeform":false,"intent_first":true,"intent_second":true,"intent_other":false})
        );
    }
}

#[tokio::test]
async fn freeform_no_wake_and_literal_original_remainder() {
    let base = json!({"options":{"text":"Ｈｅｙ RIELA,  Please keep  My Case!", "wakePhrases":["hey riela"], "intents":[{"id":"lights", "patterns":["lights? on"]}]}});
    let output = execute(base.clone(), json!({}), None, false).await.unwrap();
    assert_eq!(
        output["payload"]["utterance"]["command"],
        "Please keep  My Case"
    );
    assert_eq!(output["when"]["freeform"], true);
    let mut missing = base.clone();
    missing["options"]["text"] = json!("please hey riela lights on");
    let output = execute(missing.clone(), json!({}), None, false)
        .await
        .unwrap();
    assert_eq!(output["when"]["no_wake"], true);
    assert_eq!(output["when"]["freeform"], false);
    assert_eq!(output["payload"]["utterance"]["command"], "");
    missing["options"]["requireWakePhrase"] = json!(false);
    let output = execute(missing, json!({}), None, false).await.unwrap();
    assert_eq!(output["when"]["intent_lights"], true);
    assert_eq!(
        output["payload"]["utterance"]["command"],
        "please hey riela lights on"
    );
}

#[tokio::test]
async fn render_is_one_pass_and_invalid_configuration_is_rejected() {
    let output = execute(json!({"options":{"text":"{{speech.text}}", "wakePhrases":["hey"]}, "context":"{{context}}"}),
        json!({"speech":{"text":"hey {{literal}}"}, "context":{"value":"{{literal}}"}}), Some("1"), true).await.unwrap();
    assert_eq!(output["payload"]["utterance"]["text"], "hey {{literal}}");
    assert_eq!(output["payload"]["utterance"]["command"], "literal");
    assert_eq!(output["payload"]["context"], json!({"value":"{{literal}}"}));
    let valid = json!({"options":{"text":"hey command", "wakePhrases":["hey"], "intents":[{"id":"one", "patterns":["command"]}]}});
    assert!(
        execute(valid.clone(), json!({}), Some("2"), false)
            .await
            .is_err()
    );
    let mut invalid = vec![];
    let mut v = valid.clone();
    v["options"]["intents"][0]["patterns"] = json!(["["]);
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["intents"][0]["id"] = json!("Invalid-ID");
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["intents"] =
        json!([{ "id":"same", "patterns":["x"] }, { "id":"same", "patterns":["y"] }]);
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["text"] = json!("x".repeat(8193));
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["wakePhrases"] = json!(vec!["hey"; 17]);
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["intents"][0]["patterns"] = json!(vec!["x"; 17]);
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["intents"][0]["patterns"] = json!(["x".repeat(257)]);
    invalid.push(v);
    let mut v = valid.clone();
    v["options"]["extra"] = json!(true);
    invalid.push(v);
    let mut v = valid;
    v["extra"] = json!(true);
    invalid.push(v);
    for config in invalid {
        assert!(
            execute(config.clone(), json!({}), None, false)
                .await
                .is_err(),
            "accepted {config}"
        );
    }
}

#[tokio::test]
async fn intent_lookbehind_and_backreference_match_in_authored_order() {
    let output = execute(
        json!({"options": {
            "text": "Hey turn ON on",
            "wakePhrases": ["hey"],
            "intents": [
                {"id": "lookbehind", "patterns": ["(?<=TURN)ON"]},
                {"id": "backreference", "patterns": [r"^turn(on)\1$"]},
                {"id": "different", "patterns": [r"^turn(off)\1$"]}
            ]
        }}),
        json!({}),
        None,
        false,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["utterance"]["intent"], "lookbehind");
    assert_eq!(
        output["payload"]["utterance"]["intents"],
        json!(["lookbehind", "backreference"])
    );
    assert_eq!(output["when"]["intent_different"], false);
}

#[tokio::test]
async fn every_intent_pattern_must_compile_within_limits() {
    for (text, later_pattern) in [
        ("hey command", "(?<=) ["),
        ("no wake", r"(?<=a)\w{1000000}"),
        ("no wake", r"\w{1000000}"),
        ("no wake", r"(?<=x)(((?=a)){24}){24}a"),
    ] {
        let result = execute(
            json!({"options": {
                "text": text,
                "wakePhrases": ["hey"],
                "intents": [{"id": "one", "patterns": ["command", later_pattern]}]
            }}),
            json!({}),
            None,
            false,
        )
        .await;
        assert!(result.is_err(), "accepted {later_pattern:?} for {text:?}");
    }
}

#[tokio::test]
async fn decomposed_hangul_wake_preserves_original_command_boundary() {
    let output = execute(
        json!({"options": {"text": "가, 원래 명령", "wakePhrases": ["가"]}}),
        json!({}),
        Some("1"),
        true,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["utterance"]["wakePhrase"], "가");
    assert_eq!(output["payload"]["utterance"]["command"], "원래 명령");
    assert_eq!(output["when"]["wake"], true);
    assert_eq!(output["when"]["freeform"], true);
}

#[tokio::test]
async fn partial_normalized_wake_leaves_original_emoji_clusters_intact() {
    for (wake, text, normalized_command) in [
        ("👍", "👍🏽,  Preserve My Case!", "🏽preservemycase"),
        ("🇯", "🇯🇵,  Preserve My Case!", "🇵preservemycase"),
        ("👩", "👩‍💻,  Preserve My Case!", "💻preservemycase"),
    ] {
        let output = execute(
            json!({"options": {"text": text, "wakePhrases": [wake]}}),
            json!({}),
            Some("1"),
            true,
        )
        .await
        .unwrap();
        let utterance = &output["payload"]["utterance"];
        assert_eq!(utterance["wakePhrase"], wake);
        assert_eq!(utterance["command"], "Preserve My Case");
        assert_eq!(utterance["normalizedCommand"], normalized_command);
    }
}

#[tokio::test]
async fn foundation_control_and_whitespace_rules_preserve_original_freeform_text() {
    let output = execute(
        json!({
            "options": {
                "text": "he\u{200B}y\u{200B} Turn\u{2060}On \u{200B}",
                "wakePhrases": ["hey"],
                "intents": [{"id": "switch", "patterns": ["^turn\u{200B}on$"]}],
            }
        }),
        json!({}),
        Some("1"),
        true,
    )
    .await
    .unwrap();
    let utterance = &output["payload"]["utterance"];
    assert_eq!(utterance["wakePhrase"], "hey");
    assert_eq!(utterance["command"], "Turn\u{2060}On");
    assert_eq!(utterance["normalizedCommand"], "turnon");
    assert_eq!(utterance["intent"], "switch");
}

#[tokio::test]
async fn wake_phrase_limit_counts_extended_graphemes() {
    let phrase = "é".repeat(256);
    let output = execute(
        json!({"options": {"text": format!("{phrase}  command"), "wakePhrases": [phrase]}}),
        json!({}),
        Some("1"),
        true,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["utterance"]["command"], "command");
    assert!(
        execute(
            json!({"options": {"text": "command", "wakePhrases": ["é".repeat(257)]}}),
            json!({}),
            Some("1"),
            true,
        )
        .await
        .is_err()
    );
}
