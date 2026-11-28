use noko_session::{ExecutionId, RunEvent, outputschema::extract_candidate};
use serde_json::json;

#[test]
fn stall_events_use_the_specified_wire_names() {
    let cases = [
        (
            RunEvent::StallDetected {
                idle_seconds: 2,
                consecutive_nudges: 3,
                handover_restarts: 4,
            },
            json!({"type":"stall_detected","idleSeconds":2,"consecutiveNudges":3,"handoverRestarts":4}),
        ),
        (
            RunEvent::StallNudgeSent {
                nudge_index: 1,
                nudge_prompt: "retry".into(),
            },
            json!({"type":"stall_nudge_sent","nudgeIndex":1,"nudgePrompt":"retry"}),
        ),
        (
            RunEvent::StallRerunTriggered { restart_index: 1 },
            json!({"type":"stall_rerun_triggered","restartIndex":1}),
        ),
        (
            RunEvent::StallHandoverRestart {
                handover_restart_index: 2,
                previous_execution_id: ExecutionId::new("old").unwrap(),
            },
            json!({"type":"stall_handover_restart","handoverRestartIndex":2,"previousExecutionId":"old"}),
        ),
        (
            RunEvent::StallExhausted {
                consecutive_nudges: 2,
                handover_restarts: 1,
            },
            json!({"type":"stall_exhausted","consecutiveNudges":2,"handoverRestarts":1}),
        ),
    ];
    for (event, wire) in cases {
        assert_eq!(serde_json::to_value(event).unwrap(), wire);
    }
}

#[test]
fn candidate_extraction_prefers_tagged_fences_and_scans_quoted_braces() {
    assert_eq!(
        extract_candidate("{\"whole\":true}"),
        Some(json!({"whole":true}))
    );
    assert_eq!(
        extract_candidate("```\n{\"generic\":true}\n```\n```json\n{\"tagged\":true}\n```"),
        Some(json!({"tagged":true}))
    );
    assert_eq!(
        extract_candidate("```\n{\"generic\":true}\n```"),
        Some(json!({"generic":true}))
    );
    assert_eq!(
        extract_candidate("prose {\"brace\":\"}\",\"nested\":{\"x\":1}} end"),
        Some(json!({"brace":"}","nested":{"x":1}}))
    );
}

#[tokio::test]
async fn follow_up_requires_observed_backend_and_cancels_child() {
    use noko_clock::FakeClock;
    use noko_session::{
        AdapterError, AdapterFuture, BackendSessionId, FollowUpBudget, FollowUpSender,
        send_observed_follow_up,
    };
    use std::{sync::Mutex, time::Duration};
    use tokio_util::sync::CancellationToken;
    #[derive(Default)]
    struct Sender(Mutex<Option<(String, CancellationToken)>>);
    impl FollowUpSender for Sender {
        fn send_follow_up<'a>(
            &'a self,
            id: &'a BackendSessionId,
            _: &'a str,
            cancel: CancellationToken,
        ) -> AdapterFuture<'a, ()> {
            *self.0.lock().unwrap() = Some((id.to_string(), cancel));
            Box::pin(std::future::pending::<Result<(), AdapterError>>())
        }
    }
    let sender = Sender::default();
    let parent = CancellationToken::new();
    let clock = FakeClock::new(chrono::Utc::now());
    let budget = FollowUpBudget {
        check_interval: Duration::from_secs(2),
        nudge_grace: Duration::from_secs(3),
        supervisor_remaining: Duration::from_secs(4),
    };
    assert!(
        send_observed_follow_up(&sender, None, "nudge", &parent, &budget, &clock)
            .await
            .is_err()
    );
    assert!(sender.0.lock().unwrap().is_none());
    parent.cancel();
    let backend = BackendSessionId::new("backend-1").unwrap();
    assert!(
        send_observed_follow_up(&sender, Some(&backend), "nudge", &parent, &budget, &clock)
            .await
            .is_err()
    );
    let recorded = sender.0.lock().unwrap();
    let (id, child) = recorded.as_ref().unwrap();
    assert_eq!(id, "backend-1");
    assert!(child.is_cancelled());
}

#[tokio::test]
async fn follow_up_delivery_deadline_cancels_only_child() {
    use noko_clock::FakeClock;
    use noko_session::{
        AdapterError, AdapterFuture, BackendSessionId, FollowUpBudget, FollowUpSender,
        send_observed_follow_up,
    };
    use std::{sync::Mutex, time::Duration};
    use tokio_util::sync::CancellationToken;
    #[derive(Default)]
    struct Sender(Mutex<Option<CancellationToken>>);
    impl FollowUpSender for Sender {
        fn send_follow_up<'a>(
            &'a self,
            _: &'a BackendSessionId,
            _: &'a str,
            child: CancellationToken,
        ) -> AdapterFuture<'a, ()> {
            *self.0.lock().unwrap() = Some(child);
            Box::pin(std::future::pending::<Result<(), AdapterError>>())
        }
    }
    for (check, grace, supervisor, earliest) in [(2, 4, 6, 2), (6, 2, 4, 2), (6, 4, 2, 2)] {
        let sender = Sender::default();
        let parent = CancellationToken::new();
        let clock = FakeClock::new(chrono::Utc::now());
        let budget = FollowUpBudget {
            check_interval: Duration::from_secs(check),
            nudge_grace: Duration::from_secs(grace),
            supervisor_remaining: Duration::from_secs(supervisor),
        };
        let backend = BackendSessionId::new("backend").unwrap();
        let mut future = Box::pin(send_observed_follow_up(
            &sender,
            Some(&backend),
            "nudge",
            &parent,
            &budget,
            &clock,
        ));
        tokio::select! { biased; _ = &mut future => panic!("unexpected immediate completion"), _ = tokio::task::yield_now() => {} }
        clock.advance(Duration::from_secs(earliest));
        assert!(future.await.is_err());
        assert!(sender.0.lock().unwrap().as_ref().unwrap().is_cancelled());
        assert!(!parent.is_cancelled());
    }
}
