#![cfg(unix)]

use crate::session::{Client, Sink, fixture, input};
use noko_ai_agents::{driver::codex::CodexDriver, executor::Executor};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn the_turn_result_keeps_the_reported_thread_total() {
    for (mode, expected) in [("usage", Some((Some(7), Some(3)))), ("plain", None)] {
        let (_dir, config) = fixture(mode, false);
        let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
        let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
        let result = session
            .prompt(CancellationToken::new(), input(), &Sink::default())
            .await
            .unwrap();
        let usage = result
            .usage
            .map(|usage| (usage.input_tokens, usage.output_tokens));
        assert_eq!(usage, expected, "{mode}");
        session.close().await.unwrap();
    }
}
