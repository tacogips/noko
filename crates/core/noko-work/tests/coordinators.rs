use noko_work::{
    decide::guard::{GuardSnapshot, GuardViolation},
    enums::ViolationAction,
    error::WorkError,
    guard_coordinator::{GuardOperations, TaskGuardCoordinator},
    handover::{
        coordinator::{HandoverCoordinator, HandoverOperations},
        model::{HandoverContract, HandoverPacket},
        sinks::{PublicationFailure, Sink, SinkRef},
    },
    ids::EvidenceId,
    task::{BudgetGuard, GuardPolicy},
    workspace::WorkspaceFuture,
};
use serde_json::{Map, json};
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

type Events = Arc<Mutex<Vec<String>>>;
struct Operations(Events);
impl HandoverOperations for Operations {
    fn prepare(&self) -> WorkspaceFuture<'_, HandoverPacket> {
        Box::pin(async move {
            self.0.lock().unwrap().push("prepare".into());
            Ok(HandoverPacket::new(HandoverContract {
                guard_policy: json!({}),
                properties: Map::new(),
            }))
        })
    }
    fn seal<'a>(&'a self, packet: &'a HandoverPacket) -> WorkspaceFuture<'a, ()> {
        Box::pin(async move {
            assert!(!packet.digest.is_empty());
            self.0.lock().unwrap().push("seal".into());
            Ok(())
        })
    }
    fn record_sink<'a>(
        &'a self,
        _: &'a HandoverPacket,
        reference: &'a SinkRef,
    ) -> WorkspaceFuture<'a, ()> {
        Box::pin(async move {
            self.0
                .lock()
                .unwrap()
                .push(format!("record:{}", reference.sink_id));
            Ok(())
        })
    }
    fn record_publication_failure<'a>(
        &'a self,
        _: &'a HandoverPacket,
        failure: &'a PublicationFailure,
    ) -> WorkspaceFuture<'a, ()> {
        Box::pin(async move {
            self.0
                .lock()
                .unwrap()
                .push(format!("failure:{}", failure.sink_id));
            Ok(())
        })
    }
}
struct TestSink {
    id: &'static str,
    fail: bool,
    events: Events,
    cancel: Option<CancellationToken>,
}
impl Sink for TestSink {
    fn id(&self) -> &str {
        self.id
    }
    fn publish<'a>(&'a self, _: &'a HandoverPacket) -> WorkspaceFuture<'a, SinkRef> {
        Box::pin(async move {
            self.events
                .lock()
                .unwrap()
                .push(format!("publish:{}", self.id));
            if let Some(token) = &self.cancel {
                token.cancel();
            }
            if self.fail {
                Err(WorkError("failed".into()))
            } else {
                Ok(SinkRef {
                    sink_id: self.id.into(),
                    location: "location".into(),
                })
            }
        })
    }
}
#[tokio::test]
async fn sink_failure_is_recorded_after_seal_and_fanout_continues() {
    let events = Events::default();
    let ops = Operations(events.clone());
    let first = TestSink {
        id: "first",
        fail: true,
        events: events.clone(),
        cancel: None,
    };
    let second = TestSink {
        id: "second",
        fail: false,
        events: events.clone(),
        cancel: None,
    };
    let result = HandoverCoordinator {
        operations: &ops,
        sinks: &[&first, &second],
    }
    .seal(&CancellationToken::new())
    .await
    .unwrap();
    assert_eq!(result.references.len(), 1);
    assert!(!result.cancelled);
    assert_eq!(
        *events.lock().unwrap(),
        [
            "prepare",
            "seal",
            "publish:first",
            "failure:first",
            "publish:second",
            "record:second"
        ]
    );
}
#[tokio::test]
async fn cancellation_stops_remaining_sinks_after_recording_completed_reference() {
    let events = Events::default();
    let ops = Operations(events.clone());
    let token = CancellationToken::new();
    let first = TestSink {
        id: "first",
        fail: false,
        events: events.clone(),
        cancel: Some(token.clone()),
    };
    let second = TestSink {
        id: "second",
        fail: false,
        events: events.clone(),
        cancel: None,
    };
    let result = HandoverCoordinator {
        operations: &ops,
        sinks: &[&first, &second],
    }
    .seal(&token)
    .await
    .unwrap();
    assert!(result.cancelled);
    assert_eq!(result.references.len(), 1);
    assert_eq!(
        *events.lock().unwrap(),
        ["prepare", "seal", "publish:first", "record:first"]
    );
}
struct GuardStore(Events);
impl GuardOperations for GuardStore {
    fn save_immutable_guard_evidence<'a>(
        &'a self,
        _: &'a GuardViolation,
    ) -> WorkspaceFuture<'a, EvidenceId> {
        Box::pin(async move {
            self.0.lock().unwrap().push("evidence".into());
            Ok(EvidenceId::new("evidence-1").unwrap())
        })
    }
    fn warn<'a>(&'a self, _: &'a EvidenceId) -> WorkspaceFuture<'a, ()> {
        Box::pin(async move {
            self.0.lock().unwrap().push("warn".into());
            Ok(())
        })
    }
    fn fail<'a>(&'a self, _: &'a EvidenceId, rule: &'a str) -> WorkspaceFuture<'a, ()> {
        Box::pin(async move {
            self.0.lock().unwrap().push(rule.into());
            Ok(())
        })
    }
    fn ask_director<'a>(&'a self, _: &'a EvidenceId) -> WorkspaceFuture<'a, ()> {
        Box::pin(async move {
            self.0.lock().unwrap().push("director".into());
            Ok(())
        })
    }
}
#[tokio::test]
async fn guard_persists_evidence_before_configured_action() {
    for (action, expected) in [
        (ViolationAction::Warn, "warn"),
        (ViolationAction::Fail, "guard-policy-fail"),
        (ViolationAction::AskDirector, "director"),
    ] {
        let events = Events::default();
        let store = GuardStore(events.clone());
        let policy = GuardPolicy {
            on_violation: action,
            budget: Some(BudgetGuard {
                max_total_tokens: Some(5),
                ..Default::default()
            }),
            ..Default::default()
        };
        let snapshot = GuardSnapshot {
            tokens: 5,
            ..Default::default()
        };
        let ids = TaskGuardCoordinator { operations: &store }
            .evaluate(&policy, &snapshot)
            .await
            .unwrap();
        assert_eq!(ids.len(), 1);
        assert_eq!(*events.lock().unwrap(), ["evidence", expected]);
    }
}
