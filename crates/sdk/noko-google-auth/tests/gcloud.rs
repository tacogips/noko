#![cfg(unix)]
use noko_google_auth::gcloud::{
    ProcessError, ProcessRunner, TokioProcessRunner, isolated_environment, resolve_executable,
};
use noko_tool_kit::EnvMap;
use std::{os::unix::fs::PermissionsExt, path::Path, time::Duration};
use tokio_util::sync::CancellationToken;

fn mock(script: &str) -> (tempfile::TempDir, EnvMap) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("gcloud");
    std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = EnvMap::new();
    env.insert("PATH".into(), dir.path().to_str().unwrap().into());
    (dir, env)
}

#[test]
fn explicit_environment_isolated_and_override_validated() {
    let mut env = EnvMap::new();
    env.insert("GOOGLE_APPLICATION_CREDENTIALS".into(), "secret".into());
    env.insert(
        "CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE".into(),
        "secret".into(),
    );
    env.insert("NOKO_GOOGLE_GCLOUD_PATH".into(), "relative".into());
    assert!(matches!(
        resolve_executable(&env),
        Err(ProcessError::Executable)
    ));
    let child = isolated_environment(&env, Path::new("/tmp/profile"));
    assert!(!child.contains_key("GOOGLE_APPLICATION_CREDENTIALS"));
    assert!(!child.contains_key("CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE"));
    assert_eq!(child["CLOUDSDK_CONFIG"], "/tmp/profile/gcloud");
}

#[test]
fn legacy_gateway_executable_override_is_ignored() {
    let (dir, mut env) = mock("printf token");
    env.insert("GOOGLE_GATEWAY_GCLOUD_PATH".into(), "relative".into());
    assert_eq!(resolve_executable(&env).unwrap(), dir.path().join("gcloud"));
}

#[tokio::test]
async fn captures_output_and_refuses_excess() {
    let (_dir, env) = mock("printf token");
    let output = TokioProcessRunner
        .run(
            &[],
            &env,
            Path::new("/tmp/profile"),
            false,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(output.stdout, b"token");
    let (_dir, env) = mock("/usr/bin/yes x | /usr/bin/head -c 9000");
    assert!(matches!(
        TokioProcessRunner
            .run(
                &[],
                &env,
                Path::new("/tmp/profile"),
                false,
                CancellationToken::new()
            )
            .await,
        Err(ProcessError::OutputTooLarge)
    ));
}

#[tokio::test]
async fn cancellation_terminates_process() {
    let (_dir, env) = mock("exec /bin/sleep 30");
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let task = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        trigger.cancel();
    });
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        TokioProcessRunner.run(&[], &env, Path::new("/tmp/profile"), false, cancel),
    )
    .await
    .unwrap();
    task.await.unwrap();
    assert!(matches!(result, Err(ProcessError::Cancelled)));
}

#[tokio::test]
async fn cancellation_kills_descendant_after_leader_exits() {
    let (dir, mut env) = mock(
        "exec /usr/bin/python3 -c 'import os,signal,time; p=os.fork(); p and os._exit(0); signal.signal(signal.SIGTERM,signal.SIG_IGN); time.sleep(3); open(os.environ[\"MARKER\"],\"w\").write(\"survived\")'",
    );
    let marker = dir.path().join("marker");
    env.insert("MARKER".into(), marker.to_str().unwrap().into());
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let task = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        trigger.cancel();
    });
    let result = tokio::time::timeout(
        Duration::from_secs(6),
        TokioProcessRunner.run(&[], &env, dir.path(), false, cancel),
    )
    .await
    .unwrap();
    task.await.unwrap();
    assert!(matches!(result, Err(ProcessError::Cancelled)));
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!marker.exists());
}
