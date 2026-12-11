use noko_plugin_pdf_cli::{Context, Role, SupervisorMode, dispatch};
use noko_plugin_pdf_core::synth;
#[test]
fn workflow_text_and_policy() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "Hello")).unwrap();
    let mut ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: true,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    for op in ["text", "info"] {
        ctx.stdin=serde_json::to_vec(&serde_json::json!({"version":"1","stepId":"s","addon":{"inputs":{"operation":op,"path":"a.pdf"}}})).unwrap();
        let r = dispatch(Role::Reader, &["workflow-read".into()], &ctx, None);
        let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
        assert_eq!(v["status"], "ok");
        assert_eq!(v["stepId"], "s");
    }
    for req in [
        serde_json::json!({"version":"2","addon":{"inputs":{"operation":"info","path":"a.pdf"}}}),
        serde_json::json!({"addon":{"inputs":{"operation":"merge","path":"a.pdf"}}}),
        serde_json::json!({"addon":{"config":{"worker":"x"},"inputs":{"operation":"info","path":"a.pdf"}}}),
    ] {
        ctx.stdin = serde_json::to_vec(&req).unwrap();
        let r = dispatch(Role::Reader, &["workflow-read".into()], &ctx, None);
        let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
        assert_eq!(v["error"]["kind"], "policyDenied");
    }
}
#[test]
fn workflow_relative_escape_is_denied() {
    let dir = tempfile::tempdir().unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: serde_json::to_vec(
            &serde_json::json!({"addon":{"inputs":{"operation":"info","path":"../outside.pdf"}}}),
        )
        .unwrap(),
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    let r = dispatch(Role::Reader, &["workflow-read".into()], &ctx, None);
    let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
    assert_eq!(v["error"]["kind"], "pathEscape");
}
#[test]
fn workflow_does_not_echo_password() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::encrypted_aes256("secret")).unwrap();
    let ctx=Context { working_directory:dir.path().to_owned(),plugin_mode:true,stdin:serde_json::to_vec(&serde_json::json!({"addon":{"inputs":{"operation":"info","path":"a.pdf","password":"secret"}}})).unwrap(),worker_executable:None,supervisor:SupervisorMode::InProcess };
    let r = dispatch(Role::Reader, &["workflow-read".into()], &ctx, None);
    assert_eq!(r.exit_code, 0, "{}", r.output);
    assert!(!r.output.contains("secret"));
}
#[test]
fn workflow_conditions_reflect_text_and_failures() {
    use noko_plugin_pdf_cli::workflow::workflow_envelope;
    let addon = serde_json::json!({});
    let step = serde_json::json!("s");
    let info = workflow_envelope(
        &addon,
        &step,
        "info",
        serde_json::json!({}),
        serde_json::json!([]),
    )
    .unwrap();
    assert_eq!(info["when"]["has_text"], false);
    assert_eq!(info["when"]["has_failures"], false);
    let text = workflow_envelope(
        &addon,
        &step,
        "text",
        serde_json::json!({"pages":[{"text":"hello","error":null},{"text":"","error":"bad page"}]}),
        serde_json::json!([]),
    )
    .unwrap();
    assert_eq!(text["when"]["has_text"], true);
    assert_eq!(text["when"]["has_failures"], true);
    let invalid = workflow_envelope(
        &addon,
        &step,
        "validate",
        serde_json::json!({"valid":false}),
        serde_json::json!([]),
    )
    .unwrap();
    assert_eq!(invalid["when"]["has_failures"], true);
}

#[test]
fn envelope_redacts_nested_passwords_everywhere() {
    use noko_plugin_pdf_cli::workflow::workflow_envelope;
    let value = serde_json::json!({"nested":[{"password":"addon-secret"}]});
    let step = serde_json::json!({"deep":{"userPassword":"step-secret"}});
    let result = serde_json::json!({"deep":[{"ownerPassword":"result-secret"}]});
    let outputs = serde_json::json!([{"nested":{"password":"output-secret"}}, {"nested":[{"userPassword":"other-secret"}]}]);
    let envelope = workflow_envelope(&value, &step, "info", result, outputs)
        .unwrap()
        .to_string();
    for secret in [
        "addon-secret",
        "step-secret",
        "result-secret",
        "output-secret",
        "other-secret",
    ] {
        assert!(!envelope.contains(secret));
    }
}

#[test]
fn envelope_redacts_normalized_password_keys_in_all_payloads() {
    use noko_plugin_pdf_cli::workflow::workflow_envelope;
    let nested = serde_json::json!({"level": [{"deeper": {
        "Password": "secret-one",
        "user_password": "secret-two",
        "owner-password": "secret-three",
        "pdfPassword": "secret-four",
        "safe": "retained"
    }}]});
    let envelope = workflow_envelope(
        &nested,
        &serde_json::Value::Null,
        "info",
        nested.clone(),
        serde_json::json!([nested]),
    )
    .unwrap();
    for section in [
        &envelope["addon"],
        &envelope["pdf"]["result"],
        &envelope["pdf"]["outputs"][0],
    ] {
        let inner = &section["level"][0]["deeper"];
        assert_eq!(inner, &serde_json::json!({"safe": "retained"}));
    }
}

#[test]
fn redaction_failure_suppresses_workflow_response() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "Hello")).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(), plugin_mode: true,
        stdin: serde_json::to_vec(&serde_json::json!({"stepId":"REDACTED","addon":{"inputs":{"operation":"info","path":"a.pdf","password":"REDACTED"}}})).unwrap(),
        worker_executable: None, supervisor: SupervisorMode::InProcess,
    };
    let response = dispatch(Role::Reader, &["workflow-read".into()], &ctx, None);
    assert!(response.suppressed);
    assert_eq!(response.exit_code, 2);
    assert!(response.output.is_empty());
}
