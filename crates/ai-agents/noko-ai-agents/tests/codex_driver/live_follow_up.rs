use std::{sync::Arc, time::Duration};

use noko_ai_agents::{
    driver::codex::CodexDriver,
    executor::{Executor, LiveTurnIdentity},
};
use tokio_util::sync::CancellationToken;

use super::session::{Client, Sink, fixture, input};

#[tokio::test]
async fn live_follow_up_targets_two_turns_and_rejects_stale_identity() {
    let (dir, config) = fixture("steer", false);
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let capability = session.live_follow_up().unwrap();
    let mut updates = capability.subscribe();
    let sink = Sink::default();
    let cancel = CancellationToken::new();
    let first = async {
        loop {
            updates.changed().await.unwrap();
            let identity = updates.borrow_and_update().clone();
            if let Some(identity) = identity {
                for (thread, turn) in [("wrong-thread", "turn-1"), ("thread-1", "wrong-turn")] {
                    let wrong = LiveTurnIdentity::new(thread.into(), turn.into()).unwrap();
                    assert!(
                        capability
                            .send(&wrong, "wrong identity", cancel.clone())
                            .await
                            .is_err()
                    );
                }
                capability
                    .send(&identity, "first message", cancel.clone())
                    .await
                    .unwrap();
                std::fs::write(dir.path().join("release"), b"release").unwrap();
                break identity;
            }
        }
    };
    let (result, first_id) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(session.prompt(cancel.clone(), input(), &sink), first)
    })
    .await
    .unwrap();
    result.unwrap();
    let second = async {
        loop {
            updates.changed().await.unwrap();
            if let Some(identity) = updates.borrow_and_update().clone() {
                assert_ne!(identity, first_id);
                assert!(
                    capability
                        .send(&first_id, "stale", cancel.clone())
                        .await
                        .is_err()
                );
                capability
                    .send(&identity, "second message", cancel.clone())
                    .await
                    .unwrap();
                std::fs::write(dir.path().join("release"), b"release").unwrap();
                break identity;
            }
        }
    };
    let (result, second_id) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(session.prompt(cancel.clone(), input(), &sink), second)
    })
    .await
    .unwrap();
    result.unwrap();
    assert!(capability.send(&second_id, "late", cancel).await.is_err());
    session.close().await.unwrap();
    let messages: Vec<serde_json::Value> = std::fs::read_to_string(dir.path().join("wire"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let steers: Vec<_> = messages
        .iter()
        .filter(|v| v["method"] == "turn/steer")
        .collect();
    assert_eq!(steers.len(), 2);
    assert_eq!(steers[0]["params"]["threadId"], "thread-1");
    assert_eq!(steers[0]["params"]["expectedTurnId"], "turn-1");
    assert_eq!(steers[0]["params"]["input"][0]["text"], "first message");
    assert_eq!(steers[1]["params"]["expectedTurnId"], "turn-2");
    assert_eq!(steers[1]["params"]["input"][0]["text"], "second message");
    assert!(!messages.iter().any(|v| v["method"] == "thread/resume"));
}

#[tokio::test]
async fn cancelled_queued_steer_never_reaches_server() {
    use std::{
        future::{Future, poll_fn},
        task::Poll,
    };

    let (dir, config) = fixture("queued", false);
    let script_path = dir.path().join("codex");
    let script = std::fs::read_to_string(&script_path).unwrap();
    let server = r#"if [ "$MODE" = queued ]; then
  while [ ! -e "$MARKER" ]; do /bin/sleep 0.01; done
  while IFS= read -r request; do
    printf '%s\n' "$request" >> "$LOG"
    case "$request" in *barrier-message*) : > "$RELEASE"; break;; esac
  done
  while IFS= read -r ignored; do :; done
  exit 0
fi
"#;
    std::fs::write(
        &script_path,
        script.replace(
            "if [ \"$MODE\" = steer ]; then",
            &(server.to_owned() + "if [ \"$MODE\" = steer ]; then"),
        ),
    )
    .unwrap();
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let capability = session.live_follow_up().unwrap();
    let mut updates = capability.subscribe();
    let turn_cancel = CancellationToken::new();
    let sink = Sink::default();
    let control = async {
        let identity = loop {
            updates.changed().await.unwrap();
            if let Some(identity) = updates.borrow_and_update().clone() {
                break identity;
            }
        };
        let large = "x".repeat(1024 * 1024);
        let second_cancel = CancellationToken::new();
        let first = capability.send(&identity, &large, CancellationToken::new());
        let second = capability.send(&identity, "cancelled-message", second_cancel.clone());
        let barrier = capability.send(&identity, "barrier-message", CancellationToken::new());
        tokio::pin!(first, second, barrier);
        poll_fn(|cx| {
            assert!(first.as_mut().poll(cx).is_pending());
            assert!(second.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        second_cancel.cancel();
        poll_fn(|cx| {
            assert!(barrier.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        std::fs::write(dir.path().join("marker"), b"release").unwrap();
        tokio::time::timeout(Duration::from_secs(10), async {
            while !dir.path().join("release").exists() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
        assert!(wire.contains("barrier-message"));
        assert!(
            !wire.contains("cancelled-message"),
            "cancelled queued steer reached the server"
        );
        assert!(matches!(
            second.await,
            Err(noko_ai_agents::core::AgentError::Cancelled)
        ));
        turn_cancel.cancel();
    };
    let (_prompt_result, ()) = tokio::time::timeout(Duration::from_secs(15), async {
        tokio::join!(session.prompt(turn_cancel.clone(), input(), &sink), control)
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn completed_turn_rejects_unpolled_queued_steer() {
    use std::{
        future::{Future, poll_fn},
        task::Poll,
    };

    let (dir, config) = fixture("expiry", false);
    let script_path = dir.path().join("codex");
    let script = std::fs::read_to_string(&script_path).unwrap();
    let server = r#"if [ "$MODE" = expiry ]; then
  while [ ! -e "$MARKER" ]; do /bin/sleep 0.01; done
  printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}'
  while [ ! -e "$RELEASE" ]; do /bin/sleep 0.01; done
  while IFS= read -r request; do
    printf '%s\n' "$request" >> "$LOG"
    case "$request" in
      *'"method":"turn/start"'*)
        id=$(printf '%s' "$request" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        printf '{"id":%s,"result":{"turn":{"id":"turn-2"}}}\n' "$id" ;;
      *barrier-message*)
        id=$(printf '%s' "$request" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        printf '{"id":%s,"result":{"turnId":"turn-2"}}\n' "$id"
        while [ ! -e "$RELEASE.done" ]; do /bin/sleep 0.01; done
        printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-2","status":"completed"}}}'
        break ;;
    esac
  done
  while IFS= read -r ignored; do :; done
  exit 0
fi
"#;
    std::fs::write(
        &script_path,
        script.replace(
            "if [ \"$MODE\" = steer ]; then",
            &(server.to_owned() + "if [ \"$MODE\" = steer ]; then"),
        ),
    )
    .unwrap();
    let driver = CodexDriver::new(Arc::new(noko_clock::SystemClock));
    let mut session = driver.open_session(config, Arc::new(Client)).await.unwrap();
    let capability = session.live_follow_up().unwrap();
    let mut updates = capability.subscribe();
    let parent = CancellationToken::new();
    let sink = Sink::default();
    let control = async {
        let identity = loop {
            updates.changed().await.unwrap();
            if let Some(identity) = updates.borrow_and_update().clone() {
                break identity;
            }
        };
        let large = "x".repeat(1024 * 1024);
        let first = capability.send(&identity, &large, CancellationToken::new());
        let stale = capability.send(&identity, "stale-message", CancellationToken::new());
        tokio::pin!(first, stale);
        poll_fn(|cx| {
            assert!(first.as_mut().poll(cx).is_pending());
            assert!(stale.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        std::fs::write(dir.path().join("marker"), b"complete").unwrap();
        loop {
            updates.changed().await.unwrap();
            if updates.borrow_and_update().is_none() {
                break;
            }
        }
        assert!(!parent.is_cancelled());
        std::fs::write(dir.path().join("release"), b"read").unwrap();
        let next = loop {
            updates.changed().await.unwrap();
            if let Some(identity) = updates.borrow_and_update().clone() {
                break identity;
            }
        };
        assert_ne!(identity, next);
        capability
            .send(&next, "barrier-message", CancellationToken::new())
            .await
            .unwrap();
        let wire = std::fs::read_to_string(dir.path().join("wire")).unwrap();
        assert!(wire.contains("barrier-message"));
        assert!(
            !wire.contains("stale-message"),
            "completed turn steer reached the server"
        );
        assert!(stale.await.is_err());
        std::fs::write(dir.path().join("release.done"), b"complete").unwrap();
    };
    let prompts = async {
        session
            .prompt(parent.clone(), input(), &sink)
            .await
            .unwrap();
        session
            .prompt(parent.clone(), input(), &sink)
            .await
            .unwrap();
    };
    tokio::time::timeout(Duration::from_secs(20), async {
        tokio::join!(prompts, control);
    })
    .await
    .unwrap();
    session.close().await.unwrap();
}
