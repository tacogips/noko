use noko_clock::{Clock, SystemClock};
use noko_orchestrator::{
    approval::{ApprovalAuthority, ProposalDecision},
    caps::{LaunchDigest, WorkflowOrigin},
    control::{ControlError, DeterministicControl},
    db,
    inbox::{Inbox, InboxCommand},
    state::{
        DroneFilter, DroneRecord, DroneState, DroneStore, EscalationKind, EscalationRecord,
        EscalationStatus, Placement,
    },
};
use std::sync::Arc;

struct Fixture {
    _dir: tempfile::TempDir,
    path: std::path::PathBuf,
    clock: Arc<SystemClock>,
    inbox: Inbox,
    tasks: noko_tasks::SqliteTaskStore,
    drone: DroneRecord,
}
impl Fixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("private");
        let path = root.join("db");
        let clock = Arc::new(SystemClock);
        let store = DroneStore::new(
            db::open(&path, clock.as_ref()).unwrap(),
            clock.clone(),
            noko_redact::Redactor::new(),
        );
        let drone = DroneRecord {
            id: uuid::Uuid::now_v7().try_into().unwrap(),
            topic: "topic:test".parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            state: DroneState::Running,
            placement: Placement::Local,
            origin: WorkflowOrigin::Registered,
            launch_digest: LaunchDigest("0".repeat(64)),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: String::new(),
            updated_at: String::new(),
        };
        store.create(&drone).unwrap();
        let inbox = Inbox::new(db::open(&path, clock.as_ref()).unwrap(), clock.clone()).unwrap();
        let tasks =
            noko_tasks::SqliteTaskStore::open(&root.join("tasks.sqlite"), clock.clone()).unwrap();
        Self {
            _dir: dir,
            path,
            clock,
            inbox,
            tasks,
            drone,
        }
    }
    fn store(&self) -> DroneStore {
        DroneStore::new(
            db::open(&self.path, self.clock.as_ref()).unwrap(),
            self.clock.clone(),
            noko_redact::Redactor::new(),
        )
    }
    fn control(&self) -> DeterministicControl<'_> {
        DeterministicControl::new(
            self.store(),
            &self.inbox,
            ApprovalAuthority::new(
                db::open(&self.path, self.clock.as_ref()).unwrap(),
                self.clock.as_ref(),
                noko_redact::Redactor::new(),
            ),
            &self.tasks,
            self.clock.as_ref(),
            db::open(&self.path, self.clock.as_ref()).unwrap(),
            None,
        )
    }
    fn proposal(&self) -> noko_orchestrator::ids::ProposalId {
        let id = uuid::Uuid::now_v7();
        let db = db::open(&self.path, self.clock.as_ref()).unwrap();
        db.connection().execute("INSERT INTO proposals(proposal_id,drone_id,digest,preview_json,status,created_at,origin) VALUES (?1,?2,?3,'{}','Pending',?4,'Generated')", rusqlite::params![id.to_string(), self.drone.id.to_string(), "0".repeat(64), self.clock.now().timestamp()]).unwrap();
        id.try_into().unwrap()
    }
}
#[test]
fn control_answer_requires_pending_escalation() {
    let f = Fixture::new();
    let request_id: noko_orchestrator::ids::EscalationRequestId = "r1".parse().unwrap();
    assert!(matches!(
        f.control().answer(
            f.drone.id,
            request_id.clone(),
            noko_orchestrator::state::EscalationAnswer::Text("yes".into())
        ),
        Err(ControlError::NotPending)
    ));
    let rec = EscalationRecord {
        drone: f.drone.id,
        attempt: f.drone.attempt,
        request_id: request_id.clone(),
        kind: EscalationKind::Question {
            prompt: "question".into(),
            options: vec![],
        },
        status: EscalationStatus::Pending,
    };
    f.store().create_escalation(&rec).unwrap();
    let id = f
        .control()
        .answer(
            f.drone.id,
            request_id.clone(),
            noko_orchestrator::state::EscalationAnswer::Text("yes".into()),
        )
        .unwrap();
    assert_eq!(
        f.inbox.get(id).unwrap().unwrap().command,
        InboxCommand::Answer {
            drone: f.drone.id,
            request_id,
            answer: noko_orchestrator::inbox::InboxAnswer::Typed(
                noko_orchestrator::state::EscalationAnswer::Text("yes".into())
            )
        }
    );
}
#[test]
fn control_accepts_retry_for_recoverable_escalations() {
    let f = Fixture::new();
    for (request, kind) in [
        ("stall", EscalationKind::StallExhausted),
        ("timeout", EscalationKind::HardTimeout),
    ] {
        let request_id: noko_orchestrator::ids::EscalationRequestId = request.parse().unwrap();
        f.store()
            .create_escalation(&EscalationRecord {
                drone: f.drone.id,
                attempt: f.drone.attempt,
                request_id: request_id.clone(),
                kind,
                status: EscalationStatus::Pending,
            })
            .unwrap();
        let answer = noko_orchestrator::state::EscalationAnswer::OptionId("retry".into());
        let id = f
            .control()
            .answer(f.drone.id, request_id.clone(), answer.clone())
            .unwrap();
        assert_eq!(
            f.inbox.get(id).unwrap().unwrap().command,
            InboxCommand::Answer {
                drone: f.drone.id,
                request_id,
                answer: noko_orchestrator::inbox::InboxAnswer::Typed(answer),
            }
        );
    }
}
#[test]
fn control_cancel_enqueues_and_sets_intent() {
    let f = Fixture::new();
    let id = f.control().cancel(f.drone.id).unwrap();
    assert_eq!(
        f.store().get(f.drone.id).unwrap().unwrap().state,
        DroneState::Cancelling
    );
    assert_eq!(
        f.inbox.get(id).unwrap().unwrap().command,
        InboxCommand::Cancel { drone: f.drone.id }
    );
}
#[tokio::test]
async fn control_not_blocked_by_router_queue() {
    use noko_orchestrator::launcher::{
        StructuredTurn, TurnKind, TurnRunner, testing::ScriptedTurnRunner,
    };
    let runner = Arc::new(ScriptedTurnRunner::default());
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let holder_runner = runner.clone();
    let holder = std::thread::spawn(move || {
        let _held = holder_runner.results.lock().unwrap();
        ready_tx.send(()).unwrap();
        release_rx.recv().unwrap();
    });
    ready_rx.recv().unwrap();
    let other = runner.clone();
    let worker = tokio::task::spawn_blocking(move || {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(other.run_structured(StructuredTurn {
            kind: TurnKind::Route,
            topic: "topic:test".parse().unwrap(),
            input: serde_json::json!({}),
            timeout: std::time::Duration::from_secs(10),
        }))
    });
    tokio::time::timeout(std::time::Duration::from_secs(1), async {
        while runner.inputs.lock().unwrap().is_empty() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let f = Fixture::new();
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        tokio::task::spawn_blocking(move || {
            f.control()
                .list_drones(&DroneFilter::default())
                .map(|drones| drones.len())
        }),
    )
    .await;
    release_tx.send(()).unwrap();
    assert_eq!(result.unwrap().unwrap().unwrap(), 1);
    holder.join().unwrap();
    assert!(worker.await.unwrap().is_err());
}
#[test]
fn approve_reject_single_resolution() {
    let f = Fixture::new();
    let proposal = f.proposal();
    let mut control = f.control();
    assert!(
        control
            .approve(proposal, ProposalDecision::Reject)
            .unwrap()
            .is_none()
    );
    assert!(
        control
            .approve(proposal, ProposalDecision::Approve)
            .is_err()
    );
    assert!(f.inbox.claim_next(uuid::Uuid::now_v7()).unwrap().is_none());
}
#[test]
fn approve_enqueues_continue() {
    let f = Fixture::new();
    let proposal = f.proposal();
    assert!(
        f.control()
            .approve(proposal, ProposalDecision::Approve)
            .unwrap()
            .is_some()
    );
    assert_eq!(
        f.inbox
            .claim_next(uuid::Uuid::now_v7())
            .unwrap()
            .unwrap()
            .command,
        InboxCommand::ContinueApproved { proposal }
    );
}
