#![cfg(unix)]
//! Admission rejections reach `workflow run` users with the step, node and
//! missing proof; other run failures stay redacted.
#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::{Value, json};
use std::{os::unix::fs::PermissionsExt, path::PathBuf, process::Output};

struct Sandbox {
    env: IsolatedNokoEnv,
    root: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        let env = IsolatedNokoEnv::new();
        let root = env.root().to_path_buf();
        for name in ["work", "defs"] {
            std::fs::create_dir_all(root.join(name)).unwrap();
        }
        Self { env, root }
    }

    fn directory(&self, name: &str) -> PathBuf {
        self.root.join("defs").join(name)
    }

    fn workflow(&self, name: &str, definition: &Value) {
        let bundle = self.directory(name);
        std::fs::create_dir_all(bundle.join("nodes")).unwrap();
        // The user catalog refuses directories that others can write or read.
        for ancestor in bundle.join("nodes").ancestors() {
            if ancestor == self.root {
                break;
            }
            std::fs::set_permissions(ancestor, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::write(bundle.join("workflow.json"), definition.to_string()).unwrap();
    }

    fn node_file(&self, workflow: &str, node: &str, text: &str) {
        let path = self.directory(workflow).join("nodes");
        std::fs::write(path.join(format!("{node}.json")), text).unwrap();
    }

    fn register(&self, name: &str) -> Output {
        self.env
            .command()
            .args(["workflow", "register", "--overwrite"])
            .arg(self.directory(name))
            .output()
            .unwrap()
    }

    fn run(&self, name: &str, replies: &Value) -> Output {
        let scenario = self.root.join("scenario.json");
        std::fs::write(
            &scenario,
            json!({"mode":"strict","nodes": replies}).to_string(),
        )
        .unwrap();
        for workflow in ["reviewer", name] {
            let bundle = self.directory(workflow);
            if !bundle.exists() {
                continue;
            }
            let registered = self.register(workflow);
            assert!(
                registered.status.success(),
                "registration of {workflow}: {}",
                text(&registered)
            );
        }
        self.env
            .command()
            .args(["workflow", "run", name])
            .arg("--mock-scenario")
            .arg(scenario)
            .args(["--output", "json"])
            .current_dir(self.root.join("work"))
            .env("PATH", "/usr/bin:/bin")
            .output()
            .unwrap()
    }
}

fn text(output: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

fn agent(id: &str) -> String {
    json!({"id":id,"nodeType":"agent","executionBackend":"codex-agent","model":"synthetic-model",
        "promptTemplate":"secret-prompt-marker","variables":{}})
    .to_string()
}

fn external_fanout(sandbox: &Sandbox, node_file: &str) {
    sandbox.workflow(
        "caller",
        &json!({"workflowId":"caller","defaults":{"maxLoopIterations":2,"nodeTimeoutMs":60000},
            "entryStepId":"split",
            "nodes":[{"id":"split","nodeFile":"nodes/split.json"},{"id":"merge","nodeFile":"nodes/merge.json"}],
            "steps":[
                {"id":"split","nodeId":"split","transitions":[{"toStepId":"review","toWorkflowId":"reviewer",
                    "fanout":{"groupId":"wave","itemsFrom":"/items","joinStepId":"merge",
                        "writeOwnership":{"mode":"read-only"}}}]},
                {"id":"merge","nodeId":"merge"}]}),
    );
    sandbox.node_file("caller", "split", &agent("split"));
    sandbox.node_file("caller", "merge", &agent("merge"));
    sandbox.workflow(
        "reviewer",
        &json!({"workflowId":"reviewer","defaults":{"maxLoopIterations":2,"nodeTimeoutMs":60000},
            "entryStepId":"review",
            "nodes":[{"id":"reviewer-node","nodeFile":node_file}],
            "steps":[{"id":"review","nodeId":"reviewer-node"}]}),
    );
    sandbox.node_file("reviewer", "review", &agent("reviewer-node"));
}

fn replies() -> Value {
    json!({"split":[{"output":{"items":[{}]}}], "merge":[{"output":{}}],
        "reviewer-node":[{"output":{}}]})
}

#[test]
fn external_read_only_rejection_names_the_step_node_and_missing_proof() {
    let sandbox = Sandbox::new();
    external_fanout(&sandbox, "nodes/review.json");
    let output = sandbox.run("caller", &replies());
    assert!(!output.status.success());
    let text = text(&output);
    assert!(
        text.contains(
            "write_ownership_read_only_violated (step 'review' (node 'reviewer-node') \
             lacks a read-only proof: agentSandbox is not"
        ),
        "{text}"
    );
    assert!(!text.contains("secret-prompt-marker"), "{text}");
}

#[test]
fn an_escaping_node_file_is_refused_by_name() {
    let sandbox = Sandbox::new();
    sandbox.workflow(
        "escape",
        &json!({"workflowId":"escape","defaults":{"maxLoopIterations":2,"nodeTimeoutMs":60000},
            "entryStepId":"review",
            "nodes":[{"id":"reviewer-node","nodeFile":"../outside.json"}],
            "steps":[{"id":"review","nodeId":"reviewer-node"}]}),
    );
    std::fs::write(
        sandbox.root.join("defs/outside.json"),
        agent("reviewer-node"),
    )
    .unwrap();
    let output = sandbox.register("escape");
    assert!(!output.status.success());
    let text = text(&output);
    assert!(
        text.contains("nodeFile '../outside.json' of node 'reviewer-node' (step 'review')"),
        "{text}"
    );
}

#[test]
fn another_run_failure_stays_redacted() {
    let sandbox = Sandbox::new();
    sandbox.workflow(
        "failing",
        &json!({"workflowId":"failing","defaults":{"maxLoopIterations":2,"nodeTimeoutMs":60000},
            "entryStepId":"split",
            "nodes":[{"id":"split","nodeFile":"nodes/split.json"},{"id":"branch","nodeFile":"nodes/branch.json"},
                {"id":"merge","nodeFile":"nodes/merge.json"}],
            "steps":[
                {"id":"split","nodeId":"split","transitions":[{"toStepId":"branch",
                    "fanout":{"groupId":"wave","itemsFrom":"/items","joinStepId":"merge"}}]},
                {"id":"branch","nodeId":"branch","transitions":[{"toStepId":"merge"}]},
                {"id":"merge","nodeId":"merge"}]}),
    );
    for node in ["split", "branch", "merge"] {
        sandbox.node_file("failing", node, &agent(node));
    }
    // The fanout source output carries no item array.
    let output = sandbox.run(
        "failing",
        &json!({"split":[{"output":{"secret-output-marker":1}}],
            "branch":[{"output":{}}], "merge":[{"output":{}}]}),
    );
    assert!(!output.status.success());
    let text = text(&output);
    assert!(text.contains("Workflow execution failed"), "{text}");
    assert!(!text.contains("secret-"), "{text}");
}
