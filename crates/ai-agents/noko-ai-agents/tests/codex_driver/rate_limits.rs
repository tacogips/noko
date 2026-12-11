#![cfg(unix)]

use std::{os::unix::fs::PermissionsExt, sync::Arc, time::Duration};

use noko_ai_agents::{
    core::{AgentError, EnvMap},
    driver::codex::appserver::read_rate_limits,
};
use tokio_util::sync::CancellationToken;

async fn exercise(mode: &str) {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("codex");
    let marker = dir.path().join("ready");
    let pid = dir.path().join("pid");
    let grandchild = dir.path().join("grandchild");
    let release = dir.path().join("release");
    let _guard = GrandchildGuard(grandchild.clone());
    std::fs::write(
        &script,
        r##"#!/bin/sh
echo $$ > "$PID_FILE"
/bin/sleep 60 </dev/null >/dev/null 2>&1 &
echo $! > "$GRANDCHILD"
IFS= read -r first
case "$first" in *'"method":"initialize"'*) ;; *) exit 3;; esac
if [ "$MODE" = initialize ]; then
  : > "$MARKER"
  while :; do /bin/sleep 1; done
fi
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized
IFS= read -r second
case "$initialized" in *initialized*) ;; *) exit 4;; esac
case "$second" in *account/rateLimits/read*) ;; *) exit 5;; esac
if [ "$MODE" = rate ]; then
  : > "$MARKER"
  while :; do /bin/sleep 1; done
fi
: > "$MARKER"
while [ ! -e "$RELEASE" ]; do /bin/sleep 0.01; done
printf '%s\n' '{"id":1,"result":{"rateLimits":{"limit":42}}}'
while :; do /bin/sleep 1; done
"##,
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = EnvMap::new();
    env.insert("MODE".into(), mode.into());
    env.insert("MARKER".into(), marker.to_string_lossy().into_owned());
    env.insert("PID_FILE".into(), pid.to_string_lossy().into_owned());
    env.insert(
        "GRANDCHILD".into(),
        grandchild.to_string_lossy().into_owned(),
    );
    env.insert("RELEASE".into(), release.to_string_lossy().into_owned());
    env.insert(
        "CODEX_HOME".into(),
        dir.path()
            .join("missing-credentials")
            .to_string_lossy()
            .into_owned(),
    );
    let cancel = CancellationToken::new();
    let task_cancel = cancel.clone();
    let executable = script.to_string_lossy().into_owned();
    let task = tokio::spawn(async move {
        read_rate_limits(
            &executable,
            &env,
            Arc::new(noko_clock::SystemClock),
            task_cancel,
        )
        .await
    });
    {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !marker.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("mock did not reach requested RPC");
        let child = std::fs::read_to_string(&grandchild).unwrap();
        assert!(
            std::process::Command::new("/bin/kill")
                .args(["-0", child.trim()])
                .status()
                .unwrap()
                .success()
        );
        if mode == "responsive" {
            std::fs::write(&release, b"go").unwrap();
        } else {
            cancel.cancel();
        }
    }
    let result = tokio::time::timeout(Duration::from_secs(6), task)
        .await
        .expect("bounded teardown")
        .unwrap();
    if mode == "responsive" {
        assert_eq!(
            result.unwrap(),
            serde_json::json!({"rateLimits":{"limit":42}})
        );
    } else {
        assert!(matches!(result, Err(AgentError::Cancelled)));
    }
    let pid = std::fs::read_to_string(pid).unwrap();
    let status = std::process::Command::new("/bin/kill")
        .args(["-0", pid.trim()])
        .status()
        .unwrap();
    assert!(!status.success(), "mock child must be reaped");
    let group = rustix::process::Pid::from_raw(pid.trim().parse().unwrap()).unwrap();
    let child = std::fs::read_to_string(&grandchild).unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let gone = match rustix::process::test_kill_process_group(group) {
                Err(rustix::io::Errno::SRCH) => true,
                Ok(()) => false,
                #[cfg(target_os = "macos")]
                Err(rustix::io::Errno::PERM) => false,
                Err(error) => panic!("unexpected process group check error: {error}"),
            };
            let child_gone = !std::process::Command::new("/bin/kill")
                .args(["-0", child.trim()])
                .status()
                .unwrap()
                .success();
            if gone && child_gone {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("grandchild and process group must disappear");
}

#[tokio::test]
async fn responsive_rate_limits() {
    exercise("responsive").await;
}

#[tokio::test]
async fn cancel_silent_initialize() {
    exercise("initialize").await;
}

#[tokio::test]
async fn cancel_silent_rate_limits() {
    exercise("rate").await;
}

struct GrandchildGuard(std::path::PathBuf);
impl Drop for GrandchildGuard {
    fn drop(&mut self) {
        if let Ok(pid) = std::fs::read_to_string(&self.0) {
            let _ = std::process::Command::new("/bin/kill")
                .args(["-9", pid.trim()])
                .status();
        }
    }
}
