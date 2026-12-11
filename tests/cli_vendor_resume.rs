//! A later process continues the vendor conversation bound by an earlier one.
#![cfg(unix)]
#[path = "support/short_socket.rs"]
mod short_socket;

use serde_json::Value;
use std::{
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Command, Output},
};

struct Harness {
    root: tempfile::TempDir,
}

impl Harness {
    fn new() -> Self {
        let harness = Self {
            root: short_socket::home(),
        };
        let workflow = harness.path("workflow");
        std::fs::create_dir_all(&workflow).unwrap();
        std::fs::write(
            workflow.join("workflow.json"),
            r#"{"id":"resume","nodeRegistry":[{"id":"one","nodeFile":"node.json"}],"steps":[{"id":"one","nodeId":"one"}]}"#,
        )
        .unwrap();
        std::fs::write(
            workflow.join("node.json"),
            r#"{"nodeType":"agent","executionBackend":"claude-code-agent","promptTemplate":"ASK"}"#,
        )
        .unwrap();
        // The fake `claude` appends one line of argv per invocation.
        let claude = harness.path("claude");
        std::fs::write(
            &claude,
            format!(
                "#!/bin/sh\nprintf '%s ' \"$@\" >> '{}'\nprintf '\\n' >> '{}'\n/bin/cat >/dev/null\n/bin/cat <<'RECORDS'\n{}\n{}\nRECORDS\n",
                harness.path("argv").display(),
                harness.path("argv").display(),
                r#"{"type":"system","subtype":"init","session_id":"conv-1"}"#,
                r#"{"type":"result","subtype":"success","result":"done","session_id":"conv-1"}"#,
            ),
        )
        .unwrap();
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o700)).unwrap();
        harness
    }

    fn path(&self, name: &str) -> PathBuf {
        self.root.path().canonicalize().unwrap().join(name)
    }

    fn call_step(&self, extra: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", self.path(""))
            .env("NOKO_STATE_DIR", self.path("state"))
            .env("NOKO_CLAUDE_CODE_AGENT_EXECUTABLE", self.path("claude"))
            .current_dir(self.path(""))
            .arg("call-step")
            .arg(self.path("workflow"))
            .arg("one")
            .args(extra)
            .output()
            .unwrap()
    }

    fn invocations(&self) -> Vec<String> {
        std::fs::read_to_string(self.path("argv"))
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect()
    }
}

#[test]
fn continue_session_resumes_the_vendor_conversation_after_restart() {
    let harness = Harness::new();
    let first = harness.call_step(&[]);
    assert!(first.status.success(), "{first:?}");
    let value: Value = serde_json::from_slice(&first.stdout).unwrap();
    assert_eq!(value["status"], "completed", "{value}");
    let session = value["sessionId"].as_str().unwrap();

    let second = harness.call_step(&["--continue-session", session]);
    assert!(second.status.success(), "{second:?}");

    let invocations = harness.invocations();
    assert_eq!(invocations.len(), 2, "{invocations:?}");
    assert!(!invocations[0].contains("--resume"), "{invocations:?}");
    assert!(
        invocations[1].contains("--resume conv-1 "),
        "{invocations:?}"
    );
}
