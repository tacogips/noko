#![cfg(unix)]

use std::{os::unix::fs::PermissionsExt, sync::Arc, time::Duration};

use noko_ai_agents::{
    core::{AgentError, EnvMap},
    driver::{
        codex::appserver::read_rate_limits,
        proc::{BoundedLineFramer, MAX_STREAM_LINE_BYTES, STDERR_TAIL_BYTES, StderrTail},
    },
};
use tokio_util::sync::CancellationToken;

#[test]
fn stderr_framing_and_tail_are_bounded() {
    let mut framer = BoundedLineFramer::new(MAX_STREAM_LINE_BYTES);
    let data = vec![b'x'; MAX_STREAM_LINE_BYTES];
    assert!(framer.push_chunk(&data).unwrap().is_empty());
    assert_eq!(framer.push_chunk(b"x"), Err(MAX_STREAM_LINE_BYTES));
    let mut tail = StderrTail::new();
    tail.push(
        &vec![b'a'; STDERR_TAIL_BYTES],
        &noko_redact::Redactor::new(),
    );
    tail.push(b"last", &noko_redact::Redactor::new());
    let retained = tail.as_string();
    assert_eq!(retained.len(), STDERR_TAIL_BYTES);
    assert!(retained.ends_with("last"));
}

#[tokio::test]
async fn oversized_appserver_stderr_fails_closed_and_reaps_child() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("codex");
    let pid_file = dir.path().join("pid");
    std::fs::write(&script, "#!/bin/sh\necho $$ > \"$PID_FILE\"\nIFS= read -r first\n/usr/bin/head -c 16777217 /dev/zero >&2\nwhile :; do /bin/sleep 1; done\n").unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = EnvMap::new();
    env.insert("PID_FILE".into(), pid_file.to_string_lossy().into_owned());
    let result = tokio::time::timeout(
        Duration::from_secs(15),
        read_rate_limits(
            &script.to_string_lossy(),
            &env,
            Arc::new(noko_clock::SystemClock),
            CancellationToken::new(),
        ),
    )
    .await
    .expect("stderr overflow teardown timed out");
    assert!(matches!(
        result,
        Err(AgentError::Transport { code: -32012, .. })
    ));
    let pid = std::fs::read_to_string(pid_file).unwrap();
    let status = std::process::Command::new("/bin/kill")
        .args(["-0", pid.trim()])
        .status()
        .unwrap();
    assert!(!status.success(), "mock child must be reaped");
}
