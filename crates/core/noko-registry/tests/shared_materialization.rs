#![cfg(unix)]
use noko_registry::mutable::MutableRegistry;
use std::{fs, os::unix::fs::PermissionsExt, path::Path};

fn write(root: &Path, path: &str, value: &str) {
    let path = root.join(path);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, value).unwrap();
}

fn fixture() -> (tempfile::TempDir, std::path::PathBuf, MutableRegistry) {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let registry = base.join("registry");
    fs::create_dir_all(registry.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let store = MutableRegistry::new(registry.clone(), base);
    (temp, registry, store)
}

#[test]
fn shared_two_hop_prompt_and_local_override_use_declaring_sources() {
    let (_temp, registry, store) = fixture();
    write(
        &registry,
        "child/workflow.json",
        r#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"middle","nodeId":"bb"}}]}"#,
    );
    write(
        &registry,
        "middle/workflow.json",
        r#"{"id":"middle","nodeRegistry":[{"id":"bb","nodeFile":"node.json"}]}"#,
    );
    write(
        &registry,
        "middle/node.json",
        r#"{"nodeRef":{"workflowId":"base","nodeId":"cc"},"promptVariants":{"local":{"promptTemplateFile":"prompt.txt"}}}"#,
    );
    write(&registry, "middle/prompt.txt", "middle prompt");
    write(
        &registry,
        "base/workflow.json",
        r#"{"id":"base","nodeRegistry":[{"id":"cc","nodeFile":"node.json"}]}"#,
    );
    write(
        &registry,
        "base/node.json",
        r#"{"nodeType":"agent","promptTemplateFile":"prompt.txt","promptVariants":{"local":{"promptTemplateFile":"prompt.txt","systemPromptTemplate":"preserved"}}}"#,
    );
    write(&registry, "base/prompt.txt", "base prompt");
    write(&registry, "child/prompt.txt", "wrong child prompt");
    let bundle = store.open("child", &|_| true).unwrap();
    let payload = bundle.bundle.node_payloads.values().next().unwrap();
    assert_eq!(payload["promptTemplate"], "base prompt");
    assert_eq!(
        payload["promptVariants"]["local"]["promptTemplate"],
        "middle prompt"
    );
    assert_eq!(
        payload["promptVariants"]["local"]["systemPromptTemplate"],
        "preserved"
    );
}

#[test]
fn shared_command_executes_from_pinned_origin_after_live_replacement() {
    let (_temp, registry, store) = fixture();
    write(
        &registry,
        "child/workflow.json",
        r#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"middle","nodeId":"bb"}}]}"#,
    );
    write(
        &registry,
        "middle/workflow.json",
        r#"{"id":"middle","nodeRegistry":[{"id":"bb","nodeRef":{"workflowId":"base","nodeId":"cc"}}]}"#,
    );
    write(
        &registry,
        "base/workflow.json",
        r#"{"id":"base","nodes":[{"id":"cc","kind":"command","command":{"executable":"run.sh"}}]}"#,
    );
    write(&registry, "base/run.sh", "#!/bin/sh\nprintf pinned-base");
    fs::set_permissions(
        registry.join("base/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    write(&registry, "middle/run.sh", "#!/bin/sh\nprintf wrong-middle");
    fs::set_permissions(
        registry.join("middle/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    let bundle = store.open("child", &|_| true).unwrap();
    let payload = bundle.bundle.node_payloads.values().next().unwrap();
    let executable = payload["command"]["executable"].as_str().unwrap();
    fs::write(
        registry.join("base/run.sh"),
        "#!/bin/sh\nprintf replacement",
    )
    .unwrap();
    let output = std::process::Command::new(executable).output().unwrap();
    assert!(output.status.success());
    assert_eq!(output.stdout, b"pinned-base");
}

#[test]
fn shared_activation_denial_precedes_target_payload_read() {
    let (_temp, registry, store) = fixture();
    write(
        &registry,
        "child/workflow.json",
        r#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"disabled","nodeId":"bb"}}]}"#,
    );
    write(
        &registry,
        "disabled/workflow.json",
        "invalid JSON that must not be read",
    );
    let calls = std::cell::Cell::new(0);
    let error = store
        .open("child", &|id| {
            calls.set(calls.get() + 1);
            id != "disabled"
        })
        .unwrap_err();
    assert_eq!(calls.get(), 1);
    assert!(error.to_string().contains("inactive"), "{error}");
}

#[test]
fn shared_origin_rejects_unsafe_prompt_paths() {
    let (_temp, registry, store) = fixture();
    write(
        &registry,
        "child/workflow.json",
        r#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"base","nodeId":"bb"}}]}"#,
    );
    write(
        &registry,
        "base/workflow.json",
        r#"{"id":"base","nodeRegistry":[{"id":"bb","nodeFile":"node.json"}]}"#,
    );
    for path in ["../outside", "/absolute"] {
        write(
            &registry,
            "base/node.json",
            &serde_json::json!({"nodeType":"agent","promptTemplateFile":path}).to_string(),
        );
        assert!(store.open("child", &|_| true).is_err(), "{path}");
    }
}
