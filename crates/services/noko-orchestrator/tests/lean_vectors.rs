use noko_orchestrator::{
    caps::*,
    ids::*,
    output_ref::{AllowedTopics, DEFAULT_MAX_BYTES, OutputStore},
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    state::*,
};
use noko_tasks::{TopicId, TopicSandboxCeiling};
use std::sync::Arc;

fn drone() -> DroneId {
    DroneId::try_from(uuid::Uuid::now_v7()).unwrap()
}
fn attempt() -> AttemptId {
    1_u64.try_into().unwrap()
}
fn topic(s: &str) -> TopicId {
    s.parse().unwrap()
}

#[test]
fn lean_bd_vectors_state_machine() {
    use DroneEvent as E;
    use DroneState as S;
    let exhausted = WatchdogBudget {
        nudges_used: 3,
        max_nudges: 3,
        restarts_used: 1,
        max_restarts: 1,
    };
    let available = WatchdogBudget {
        nudges_used: 1,
        max_nudges: 3,
        restarts_used: 0,
        max_restarts: 1,
    };
    let vectors = [
        (S::Queued, E::Placed, S::Starting),
        (S::Starting, E::FirstProgress, S::Running),
        (S::Running, E::EscalationOpened, S::WaitingUser),
        (S::WaitingUser, E::NodeLost, S::Disconnected),
        (S::Stalled, E::WatchdogTick(exhausted), S::FailedStalled),
        (S::Stalled, E::WatchdogTick(available), S::Stalled),
        (S::Completed, E::FailError, S::Completed),
        (S::Running, E::CancelRequested, S::Cancelling),
        (S::Cancelling, E::CompleteOk, S::Cancelling),
        (S::Disconnected, E::NodeReconnected, S::Running),
    ];
    for (state, event, expected) in vectors {
        assert_eq!(step_drone(state, &event), expected);
    }
}
#[test]
fn lean_bd_vectors_escalation() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let db = noko_orchestrator::db::open(&root.join("state.db"), &noko_clock::SystemClock).unwrap();
    let mut store = DroneStore::new(
        db,
        Arc::new(noko_clock::SystemClock),
        noko_redact::Redactor::new(),
    );
    let id = drone();
    let a = attempt();
    let req = "request-2".parse().unwrap();
    store
        .create_escalation(&EscalationRecord {
            drone: id,
            attempt: a,
            request_id: req,
            kind: EscalationKind::StallExhausted,
            status: EscalationStatus::Pending,
        })
        .unwrap();
    let req = "request-2".parse().unwrap();
    let first = store
        .resolve_escalation(id, a, &req, EscalationAnswer::OptionId("3".into()))
        .unwrap()
        .unwrap();
    assert_eq!(
        first.status,
        EscalationStatus::Answered {
            answer: EscalationAnswer::OptionId("3".into())
        }
    );
    assert!(
        store
            .resolve_escalation(id, a, &req, EscalationAnswer::OptionId("4".into()))
            .unwrap()
            .is_none()
    );
}
fn plan() -> ResolvedLaunchPlan {
    ResolvedLaunchPlan {
        drone_id: drone(),
        attempt: attempt(),
        topic: topic("topic:a"),
        origin: WorkflowOrigin::Generated,
        payloads: Default::default(),
        definition: serde_json::json!({}),
        definition_sha256: "a".into(),
        params: serde_json::json!({}),
        caps: WorkflowCaps {
            writes_workspace: true,
            ..Default::default()
        },
        static_valid: true,
        policy_satisfied: true,
        effective_policy: TopicSandboxCeiling::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("digest".into()),
    }
}
#[test]
fn lean_bd_vectors_launch_approval() {
    let mut p = plan();
    assert!(!can_execute_launch(&p, None));
    let mut token = ApprovalToken {
        grant_id: "test-grant".into(),
        digest: p.digest.clone(),
        revoked: false,
        issuer: ApprovalIssuer::Human,
    };
    assert!(can_execute_launch(&p, Some(&token)));
    token.digest = LaunchDigest("drift".into());
    assert!(!can_execute_launch(&p, Some(&token)));
    token.digest = p.digest.clone();
    token.issuer = ApprovalIssuer::Policy;
    assert!(!can_execute_launch(&p, Some(&token)));
    p.origin = WorkflowOrigin::Registered;
    p.caps = WorkflowCaps::default();
    assert!(can_execute_launch(&p, None));
}
fn output_store() -> (tempfile::TempDir, OutputStore) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let db = noko_orchestrator::db::open(&root.join("state.db"), &noko_clock::SystemClock).unwrap();
    let store = OutputStore::open(&root, db).unwrap();
    (dir, store)
}
fn commit(store: &mut OutputStore, id: DroneId, a: AttemptId, t: &TopicId) -> OutputRefId {
    let receipt = DroneCompletionReceipt {
        drone_id: id,
        topic: t.clone(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 0,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::now_v7()).unwrap(),
    };
    store
        .commit(
            id,
            a,
            t,
            "text/plain",
            &b"output"[..],
            DEFAULT_MAX_BYTES,
            receipt,
        )
        .unwrap()
}
#[test]
fn lean_bd_vectors_output_authorization() {
    let (_dir, mut store) = output_store();
    let t = topic("topic:a");
    let id = commit(&mut store, drone(), attempt(), &t);
    assert!(
        store
            .resolve_authorized(&AllowedTopics::Only(vec![topic("topic:b")]), id)
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store
            .resolve_authorized(&AllowedTopics::Only(vec![t.clone()]), id)
            .unwrap()
            .unwrap()
            .canonical_topic,
        t
    );
}
#[test]
fn lean_bd_vectors_receipt_issue() {
    let (_dir, mut store) = output_store();
    let id = drone();
    let a = attempt();
    assert!(store.issue_receipt(id, a).unwrap().is_none());
    commit(&mut store, id, a, &topic("topic:a"));
    assert!(store.issue_receipt(id, a).unwrap().is_some());
    assert!(store.issue_receipt(id, a).unwrap().is_none());
}
#[test]
fn lean_vector_names_exist_bd() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../formal/NokoSpec/Services/BotDroneLifecycle.lean");
    let text = std::fs::read_to_string(path).unwrap();
    for n in 1..=20 {
        assert!(
            text.contains(&format!("theorem vector_bd_{n:02}")),
            "missing vector {n}"
        );
    }
}
