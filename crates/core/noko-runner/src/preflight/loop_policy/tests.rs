use noko_workflow::{
    model::{NodeId, PluginId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidationContext},
};
use serde_json::{Value, json};

use crate::preflight::{PreflightError, PreflightRequest, preflight};

fn run(required: bool, process: Value, payload: Value, role: &str) -> Result<(), PreflightError> {
    let node = json!({"id": "n", "kind": "agent"});
    run_node(required, process, node, Some(payload), role)
}

fn run_node(
    required: bool,
    process: Value,
    node: Value,
    payload: Option<Value>,
    role: &str,
) -> Result<(), PreflightError> {
    let list = if node["kind"] == "task" {
        "nodeRegistry"
    } else {
        "nodes"
    };
    let mut authored = json!({
        "id": "w",
        "defaults": {"backend": "codex-agent"},
        "loop": {"required": required, "policies": {"process": process}},
        "steps": [{"id": "only", "nodeId": "n", "role": role}]
    });
    authored[list] = json!([node]);
    let definition =
        WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
    let payloads: NodePayloads = payload
        .map(|payload| (NodeId::new("n").unwrap(), payload))
        .into_iter()
        .collect();
    let mut catalog = PluginCatalog::default();
    catalog
        .allowed
        .insert(PluginId::new("noko/git-commit").unwrap());
    preflight(
        PreflightRequest {
            definition,
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: None,
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        },
        &ValidationContext {
            catalog: &catalog,
            actions: &[],
        },
    )
    .map(drop)
}

fn agent() -> Value {
    json!({"executionBackend": "codex-agent", "model": "model-a"})
}

fn blocked(message: &str) -> Result<(), PreflightError> {
    Err(PreflightError::PolicyBlocked(message.into()))
}

#[test]
fn required_loop_denies_a_backend_outside_the_allowed_list() {
    let process = json!({"allowedBackends": ["claude-code-agent"]});
    assert_eq!(
        run(true, process.clone(), agent(), "worker"),
        blocked("loop policy denied process.allowedBackends: step only uses backend codex-agent")
    );
    assert_eq!(run(false, process, agent(), "worker"), Ok(()));
    let allowed = json!({"allowedBackends": ["codex-agent"]});
    assert_eq!(run(true, allowed, agent(), "worker"), Ok(()));
}

#[test]
fn required_worker_model_applies_to_worker_steps_only() {
    let process = json!({"requiredWorkerModel": "model-b"});
    assert_eq!(
        run(true, process.clone(), agent(), "worker"),
        blocked(
            "loop policy denied process.requiredWorkerModel: step only model model-a, required model-b"
        )
    );
    assert_eq!(run(true, process, agent(), "manager"), Ok(()));
}

#[test]
fn nested_process_denial_matches_whole_command_words() {
    use super::{command_line, invokes};
    let fields = |executable: &str, argument: &str| {
        json!({"command": {"executable": executable, "arguments": ["-c", argument]}})
            .as_object()
            .cloned()
            .unwrap()
    };
    let nested = command_line(&fields("sh", "true;RIELA workflow run x")).unwrap();
    assert!(invokes(&nested, "riela"));
    assert!(!invokes(&nested, "codex"));
    let similar = command_line(&fields("sh", "/opt/bin/codex-helper rielax")).unwrap();
    assert!(!invokes(&similar, "riela"));
    assert!(!invokes(&similar, "codex"));
}

fn stdio_payload(kind: &str, line: &str) -> Value {
    match kind {
        "command" => json!({
            "nodeType": "command",
            "command": {"executable": "sh", "arguments": ["-c", line]}
        }),
        _ => json!({
            "nodeType": "container",
            "container": {"image": "image:local", "command": ["sh", "-c", line]}
        }),
    }
}

#[test]
fn required_loop_denies_nested_processes_in_command_and_container_steps() {
    let registry = json!({"id": "n", "kind": "task", "nodeFile": "nodes/n.json"});
    for kind in ["command", "container"] {
        for (policy, executable) in [("nestedRiela", "riela"), ("nestedCodex", "codex")] {
            let step = |required, declared: &str, line: &str| {
                run_node(
                    required,
                    json!({(policy): declared}),
                    registry.clone(),
                    Some(stdio_payload(kind, line)),
                    "worker",
                )
            };
            let nested = format!("true && {executable} run x");
            assert_eq!(
                step(true, "deny", &nested),
                blocked(&format!(
                    "loop policy denied process.{policy}: step only command invokes denied nested process"
                )),
                "{kind} {policy}"
            );
            assert_eq!(step(false, "deny", &nested), Ok(()));
            assert_eq!(step(true, "allow", &nested), Ok(()));
            assert_eq!(step(true, "prompt", &nested), Ok(()));
            assert_eq!(step(true, "deny", "echo done"), Ok(()));
        }
        let backends = |allowed: &str| {
            run_node(
                true,
                json!({"allowedBackends": [allowed]}),
                registry.clone(),
                Some(stdio_payload(kind, "echo done")),
                "worker",
            )
        };
        assert_eq!(backends(kind), Ok(()));
        assert_eq!(
            backends("codex-agent"),
            blocked(&format!(
                "loop policy denied process.allowedBackends: step only uses backend {kind}"
            ))
        );
    }
}

#[test]
fn steps_without_an_evaluated_payload_are_skipped() {
    let process = json!({
        "allowedBackends": ["claude-code-agent"],
        "requiredWorkerModel": "model-b"
    });
    for node in [
        json!({"id": "n", "kind": "plugin", "pluginId": "noko/git-commit"}),
        json!({"id": "n", "kind": "task", "addon": {"name": "noko/git-commit"}}),
        json!({"id": "n", "kind": "projection"}),
        json!({"id": "n", "kind": "sleep"}),
    ] {
        assert_eq!(
            run_node(true, process.clone(), node.clone(), None, "worker"),
            Ok(()),
            "{node}"
        );
    }
}
