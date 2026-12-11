//! `thread/resume` carries the authored restrictions of a new thread.
#![cfg(unix)]

use super::session::{Client, Sink, fixture, input};
use noko_ai_agents::{driver::codex::CodexDriver, executor::Executor};
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn resumed_session_keeps_authored_restrictions() {
    let (dir, mut config) = fixture("normal", false);
    config.vendor_session_id = Some("thread-1".into());
    config.model = Some("model-1".into());
    config.working_dir = Some(dir.path().to_path_buf());
    config.arguments = vec!["--sandbox".into(), "read-only".into()];
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    tokio::time::timeout(
        Duration::from_secs(5),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap()
    .unwrap();
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
    let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
    let thread: serde_json::Value = serde_json::from_str(wire.lines().next().unwrap()).unwrap();
    assert_eq!(thread["method"], "thread/resume");
    assert_eq!(
        thread["params"],
        serde_json::json!({
            "threadId":"thread-1",
            "excludeTurns":true,
            "model":"model-1",
            "cwd":dir.path(),
            "sandbox":"read-only",
            "approvalPolicy":"never",
        })
    );
}

/// Run one turn and report the thread id the driver offers for resume.
async fn offered_thread(ephemeral: bool) -> (Option<String>, Option<String>, String) {
    let (dir, mut config) = fixture("normal", ephemeral);
    config.working_dir = Some(dir.path().to_path_buf());
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        session.prompt(CancellationToken::new(), input(), &Sink::default()),
    )
    .await
    .unwrap()
    .unwrap();
    let live = session.vendor_session_id().map(str::to_owned);
    tokio::time::timeout(Duration::from_secs(6), session.close())
        .await
        .unwrap()
        .unwrap();
    let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
    (result.vendor_session_id, live, wire)
}

#[tokio::test]
async fn an_ephemeral_thread_is_not_offered_for_resume() {
    let (turn, live, wire) = offered_thread(true).await;
    assert!(wire.lines().next().unwrap().contains(r#""ephemeral":true"#));
    assert_eq!(turn, None);
    assert_eq!(live, None);
}

#[tokio::test]
async fn a_stored_thread_is_offered_for_resume() {
    let (turn, live, wire) = offered_thread(false).await;
    assert!(
        wire.lines()
            .next()
            .unwrap()
            .contains(r#""ephemeral":false"#)
    );
    assert_eq!(turn.as_deref(), Some("thread-1"));
    assert_eq!(live.as_deref(), Some("thread-1"));
}
