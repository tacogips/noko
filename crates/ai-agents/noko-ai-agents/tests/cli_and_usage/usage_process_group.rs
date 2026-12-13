#![cfg(unix)]

use noko_ai_agents::{
    core::EnvMap,
    utilities::usage::{
        UsageCommandRunner, UsageCommandSpec, UsageErrorCode, runner::DefaultUsageCommandRunner,
    },
};
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;

fn spec(script: &str, cwd: &Path) -> UsageCommandSpec {
    UsageCommandSpec {
        executable: "/bin/sh".into(),
        args: vec!["-c".into(), script.into()],
        cwd: Some(cwd.to_path_buf()),
        env: EnvMap::new(),
        timeout: Duration::from_secs(15),
        max_output_bytes: 65_536,
        watch_status_file: None,
    }
}

async fn wait_for_marker(path: &Path) -> String {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(value) = std::fs::read_to_string(path)
                && value.split_whitespace().count() == 2
            {
                return value;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("child pid marker")
}

async fn assert_group_gone(marker: &str) {
    let pids: Vec<_> = marker
        .split_whitespace()
        .map(|s| rustix::process::Pid::from_raw(s.parse().unwrap()).unwrap())
        .collect();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if pids
                .iter()
                .all(|pid| rustix::process::test_kill_process(*pid).is_err())
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("usage child and descendant must be terminated");
}

const PROCESS_SCRIPT: &str = "/bin/sleep 60 & child=$!; printf '%s %s\\n' $$ $child > pids; wait";

#[tokio::test]
async fn outer_timeout_drop_kills_child_and_descendant() {
    let dir = tempfile::tempdir().unwrap();
    let request = spec(PROCESS_SCRIPT, dir.path());
    let runner = DefaultUsageCommandRunner::new(std::sync::Arc::new(noko_clock::SystemClock));
    let future = runner.run(request, CancellationToken::new());
    let marker_path = dir.path().join("pids");
    let (result, marker) = tokio::join!(
        tokio::time::timeout(Duration::from_millis(500), future),
        wait_for_marker(&marker_path)
    );
    assert!(result.is_err());
    assert_group_gone(&marker).await;
}

#[tokio::test]
async fn cancellation_kills_child_and_descendant() {
    let dir = tempfile::tempdir().unwrap();
    let request = spec(PROCESS_SCRIPT, dir.path());
    let token = CancellationToken::new();
    let cancel = token.clone();
    let marker = dir.path().join("pids");
    let runner = DefaultUsageCommandRunner::new(std::sync::Arc::new(noko_clock::SystemClock));
    let (result, marker) = tokio::join!(runner.run(request, token), async {
        let value = wait_for_marker(&marker).await;
        cancel.cancel();
        value
    });
    assert_eq!(result.unwrap_err().code, UsageErrorCode::Cancelled);
    assert_group_gone(&marker).await;
}

#[tokio::test]
async fn normal_exit_and_output_overflow() {
    let dir = tempfile::tempdir().unwrap();
    let runner = DefaultUsageCommandRunner::new(std::sync::Arc::new(noko_clock::SystemClock));
    let output = runner
        .run(spec("printf ok", dir.path()), CancellationToken::new())
        .await
        .unwrap();
    assert!(output.success);
    assert_eq!(output.stdout, b"ok");
    let mut request = spec("printf 123456789", dir.path());
    request.max_output_bytes = 8;
    assert_eq!(
        runner
            .run(request, CancellationToken::new())
            .await
            .unwrap_err()
            .code,
        UsageErrorCode::InvalidResponse
    );
}
