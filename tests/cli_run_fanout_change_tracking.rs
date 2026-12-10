#![cfg(unix)]
//! `workflow run` with fanout `changeTracking`, and the read-only fanout rejection.
use serde_json::{Value, json};
use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Command, Output},
};

struct Sandbox {
    _temp: tempfile::TempDir,
    root: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for name in ["home", "state", "work", "defs/fanned"] {
            std::fs::create_dir_all(root.join(name)).unwrap();
        }
        for name in ["home", "state"] {
            std::fs::set_permissions(root.join(name), std::fs::Permissions::from_mode(0o700))
                .unwrap();
        }
        Self { _temp: temp, root }
    }

    fn path(&self, name: &str) -> String {
        self.root.join(name).into_os_string().into_string().unwrap()
    }

    fn noko(&self, args: &[&str]) -> Output {
        self.command(args).output().unwrap()
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
        command
            .args(args)
            .current_dir(self.root.join("work"))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", self.root.join("home"))
            .env("NOKO_STATE_DIR", self.root.join("state"));
        command
    }

    fn export(&self, session: &str) -> Value {
        let export = self.noko(&[
            "session",
            "export",
            session,
            "--session-store",
            &self.path("sessions"),
            "--output",
            "json",
        ]);
        assert!(export.status.success(), "{}", text(&export));
        serde_json::from_slice(&export.stdout).unwrap()
    }

    /// The failed session, found through `session list` because a failed run
    /// prints no session identifier.
    fn failed_session(&self) -> Value {
        let list = self.noko(&[
            "session",
            "list",
            "--session-store",
            &self.path("sessions"),
            "--output",
            "json",
        ]);
        assert!(list.status.success(), "{}", text(&list));
        let list: Value = serde_json::from_slice(&list.stdout).unwrap();
        let root = list
            .as_array()
            .unwrap()
            .iter()
            .find(|session| session["parentSessionId"].is_null())
            .unwrap();
        self.export(root["sessionId"].as_str().unwrap())
    }

    /// Runs the same fanout with real agent dispatch against a synthetic codex
    /// server whose branch turns execute `branch_script` in the workspace.
    fn run_agents(&self, declaration: Value, items: Value, branch_script: &str) -> Output {
        let bundle = self.root.join("defs/fanned");
        std::fs::write(
            bundle.join("workflow.json"),
            workflow(
                declaration,
                |id| json!({"id":id,"nodeFile":format!("{id}.json")}),
            ),
        )
        .unwrap();
        for id in ["source", "branch", "join"] {
            let mut node = json!({"nodeType":"agent","executionBackend":"codex-agent",
                "promptTemplate":format!("marker-{id}")});
            if id == "source" {
                node["output"] = json!({"jsonSchema":{"type":"object","required":["items"]}});
            }
            std::fs::write(bundle.join(format!("{id}.json")), node.to_string()).unwrap();
        }
        // The reply is a JSON string inside a JSON line inside a shell literal.
        let items = json!({ "items": items }).to_string();
        let items = Value::String(items).to_string();
        let items = &items[1..items.len() - 1];
        let agent = self.root.join("fake-codex");
        std::fs::write(
            &agent,
            format!(
                r#"#!/bin/sh
IFS= read -r init || exit 10
printf '%s\n' '{{"id":0,"result":{{}}}}'
IFS= read -r initialized || exit 11
IFS= read -r thread || exit 12
printf '%s\n' '{{"id":1,"result":{{"thread":{{"id":"thread-1"}}}}}}'
IFS= read -r turn || exit 13
printf '%s\n' '{{"id":2,"result":{{"turn":{{"id":"turn-1"}}}}}}'
reply='done'
case "$turn" in
  *marker-source*) reply='{items}' ;;
  *marker-branch*) {branch_script} ;;
esac
printf '{{"method":"item/completed","params":{{"threadId":"thread-1","turnId":"turn-1","item":{{"id":"m1","type":"agentMessage","text":"%s"}}}}}}\n' "$reply"
printf '%s\n' '{{"method":"turn/completed","params":{{"threadId":"thread-1","turn":{{"id":"turn-1","status":"completed"}}}}}}'
IFS= read -r shutdown || :
"#
            ),
        )
        .unwrap();
        std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
        self.command(
            &self
                .run_args(&[])
                .iter()
                .map(String::as_str)
                .collect::<Vec<_>>(),
        )
        .env("NOKO_CODEX_AGENT_EXECUTABLE", agent)
        .output()
        .unwrap()
    }

    fn run_args(&self, extra: &[&str]) -> Vec<String> {
        let mut args: Vec<String> = [
            "workflow",
            "run",
            "fanned",
            "--workflow-definition-dir",
            &self.path("defs"),
            "--session-store",
            &self.path("sessions"),
            "--artifact-root",
            &self.path("artifacts"),
            "--output",
            "json",
        ]
        .map(str::to_owned)
        .into();
        args.extend(extra.iter().map(|arg| (*arg).to_owned()));
        args
    }

    fn run(&self, declaration: Value, items: Value) -> Output {
        let bundle = self.root.join("defs/fanned");
        std::fs::write(
            bundle.join("workflow.json"),
            workflow(declaration, |id| json!({"id":id,"kind":"agent"})),
        )
        .unwrap();
        let count = items.as_array().unwrap().len();
        let scenario = json!({"mode":"strict","nodes":{
            "source": [{"output":{"items": items}}],
            "branch": vec![json!({"output":{"result":"branch"}}); count],
            "join": [{"output":{"result":"join"}}]
        }});
        std::fs::write(bundle.join("mock-scenario.json"), scenario.to_string()).unwrap();
        let scenario = self.path("defs/fanned/mock-scenario.json");
        let args = self.run_args(&["--mock-scenario", &scenario]);
        self.noko(&args.iter().map(String::as_str).collect::<Vec<_>>())
    }
}

fn workflow(declaration: Value, node: impl Fn(&str) -> Value) -> String {
    json!({
        "id": "fanned",
        "nodes": (["source", "branch", "join"].map(node)),
        "steps": [{"id":"source","nodeId":"source"}, {"id":"branch","nodeId":"branch"}, {"id":"join","nodeId":"join"}],
        "transitions": [
            {"fromStepId":"source","target":{"kind":"fanout","targetStepId":"branch","joinStepId":"join","fanoutDecl": declaration}},
            {"fromStepId":"branch","target":{"kind":"local","toStepId":"join"}}
        ]
    })
    .to_string()
}

fn text(output: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

/// Find the delivered join anywhere in the exported session.
fn find<'a>(value: &'a Value, key: &str) -> Option<&'a Value> {
    match value {
        Value::Object(map) => map
            .get(key)
            .or_else(|| map.values().find_map(|value| find(value, key))),
        Value::Array(values) => values.iter().find_map(|value| find(value, key)),
        _ => None,
    }
}

#[test]
fn run_records_change_evidence_in_the_working_directory_and_delivers_it() {
    let sandbox = Sandbox::new();
    std::fs::write(Path::new(&sandbox.path("work")).join("alpha"), "tracked").unwrap();
    let output = sandbox.run(
        json!({"groupId":"wave","itemsFrom":"/items","joinStepId":"join","concurrency":2,
            "writeOwnership":{"mode":"shared-workspace"},
            "changeTracking":{"pathsFrom":"/paths"}}),
        json!([{"paths":["alpha"]}, {"paths":["beta"]}]),
    );
    assert!(output.status.success(), "{}", text(&output));
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "completed");
    let export = sandbox.export(result["sessionId"].as_str().unwrap());
    let evidence = &find(&export, "fanoutJoin").unwrap()["changeEvidence"];
    assert_eq!(evidence["complete"], true, "{evidence}");
    assert_eq!(evidence["hasDrift"], false);
    assert_eq!(evidence["artifactPaths"].as_array().unwrap().len(), 6);
    let observations = Path::new(evidence["observationsPath"].as_str().unwrap());
    assert!(observations.starts_with(Path::new(&sandbox.path("work")).join("tmp/noko-fanout")));
    assert!(observations.is_file());
}

#[test]
fn unprovable_read_only_fanout_names_the_node_and_missing_proof() {
    let sandbox = Sandbox::new();
    let output = sandbox.run(
        json!({"groupId":"wave","itemsFrom":"/items","joinStepId":"join",
            "writeOwnership":{"mode":"read-only"}}),
        json!([{}]),
    );
    assert!(!output.status.success());
    let text = text(&output);
    assert!(
        text.contains("write_ownership_read_only_violated"),
        "{text}"
    );
    assert!(
        text.contains("step 'branch' (node 'branch') lacks a read-only proof: agentSandbox is not"),
        "{text}"
    );
}

fn tracked(extra: Value) -> Value {
    let mut declaration = json!({"groupId":"wave","itemsFrom":"/items","joinStepId":"join",
        "concurrency":1,"writeOwnership":{"mode":"shared-workspace"},
        "changeTracking":{"pathsFrom":"/paths"}});
    for (key, value) in extra.as_object().unwrap() {
        declaration[key] = value.clone();
    }
    declaration
}

/// Creates more entries than one selected directory may hold.
const OVERFLOW: &str =
    "mkdir -p tools; i=0; while [ $i -lt 600 ]; do : > tools/$i; i=$((i+1)); done";

#[test]
fn a_later_branch_overwriting_an_observed_file_reports_drift() {
    let sandbox = Sandbox::new();
    let output = sandbox.run_agents(
        tracked(json!({})),
        json!([{"paths":["a"]}, {"paths":["b","a"]}]),
        "mkdir -p a b; if [ -f a/file ]; then echo second > a/file; echo x > b/file; \
         else echo first > a/file; fi",
    );
    assert!(output.status.success(), "{}", text(&output));
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    let export = sandbox.export(result["sessionId"].as_str().unwrap());
    let evidence = &find(&export, "fanoutJoin").unwrap()["changeEvidence"];
    assert_eq!(evidence["complete"], true, "{evidence}");
    assert_eq!(evidence["hasDrift"], true, "{evidence}");
    assert_eq!(evidence["requiresSemanticReview"], true);
}

#[test]
fn a_selection_over_the_entry_limit_fails_before_any_branch_starts() {
    let sandbox = Sandbox::new();
    let tools = Path::new(&sandbox.path("work")).join("tools");
    std::fs::create_dir(&tools).unwrap();
    for index in 0..600 {
        std::fs::write(tools.join(index.to_string()), "").unwrap();
    }
    let output = sandbox.run(tracked(json!({})), json!([{"paths":["tools"]}]));
    assert!(!output.status.success(), "{}", text(&output));
    let session = sandbox.failed_session();
    assert_eq!(session["status"], "failed", "{session}");
    assert_eq!(session["failureKind"], "fanoutDispatchFailed", "{session}");
    let reason = session["executions"][0]["failureReason"].as_str().unwrap();
    assert!(reason.contains("limit"), "{reason}");
    assert!(find(&session, "fanoutJoin").is_none(), "{session}");
}

#[test]
fn evidence_that_cannot_be_reduced_fails_a_collect_all_join() {
    let sandbox = Sandbox::new();
    // The second branch outgrows the first branch's selection, so the final
    // re-observation of that selection is incomplete.
    let output = sandbox.run_agents(
        tracked(json!({"failurePolicy":"collect-all"})),
        json!([{"paths":["tools"]}, {"paths":["docs"]}]),
        &format!("if [ -f seen ]; then {OVERFLOW}; else : > seen; fi"),
    );
    assert!(!output.status.success(), "{}", text(&output));
    let session = sandbox.failed_session();
    assert_eq!(session["failureKind"], "fanoutDispatchFailed", "{session}");
    let reason = session["executions"][0]["failureReason"].as_str().unwrap();
    assert!(
        reason.contains("fanout change evidence reduction failed"),
        "{reason}"
    );
}
