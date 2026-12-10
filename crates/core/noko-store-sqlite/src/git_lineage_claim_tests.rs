//! Claim fencing of the Git lineage: a released, stale or foreign claim neither
//! stages, authorizes nor settles an attempt, and leaves the store unchanged.
use super::*;
use crate::{attempt_proof::ClaimedStore, schema};
use chrono::Utc;
use noko_session::{GitFinalizationStore, GitRoute, SessionStatus, SessionStore, StepExecution};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

struct Fixture {
    _root: tempfile::TempDir,
    store: SqliteStore,
    running: SessionSnapshot,
    request: GitAttemptRequest,
}

fn fixture(claimed: bool) -> Fixture {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let id = SessionId::new("session").unwrap();
    let execution = ExecutionId::new("execution").unwrap();
    let now = Utc::now();
    let created = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let mut running = created.clone();
    running.status = SessionStatus::Running;
    running.current_step_id = Some(StepId::new("step").unwrap());
    running.executions.push(StepExecution {
        execution_id: execution.clone(),
        step_id: StepId::new("step").unwrap(),
        node_id: NodeId::new("node").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: now,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    if claimed {
        attempt_proof::create_claimed(&store, &created, "owner", "workflow", &json!({}), "g1")
            .unwrap();
        attempt_proof::transfer(&store, &created, &running, "owner", "g1", &execution).unwrap();
    } else {
        store
            .create_owned_snapshot(&running, "owner", "workflow")
            .unwrap();
    }
    let running = store.load(&id).unwrap();
    let request = GitAttemptRequest {
        session_id: id,
        execution_id: execution,
        workflow_id: "workflow".into(),
        step_id: "step".into(),
        node_id: "node".into(),
        route: GitRoute::Commit,
        capability_digest: "a".repeat(64),
    };
    Fixture {
        _root: root,
        store,
        running,
        request,
    }
}

impl Fixture {
    fn claim(&self) -> ClaimedStore<'_> {
        ClaimedStore::bind(&self.store, &self.running, "owner", "g1").unwrap()
    }

    fn failed(&self) -> SessionSnapshot {
        let mut next = self.running.clone();
        next.executions[0].status = ExecutionStatus::Failed;
        next
    }

    fn execute(&self, sql: &str) {
        self.store
            .immediate_transaction(|tx| {
                tx.connection().execute_batch(sql).unwrap();
                Ok(())
            })
            .unwrap();
    }

    fn fence(&self) {
        self.store
            .immediate_transaction(|tx| {
                attempt_proof::fence_claims_in(tx, &self.request.session_id)
            })
            .unwrap();
    }

    /// Every lineage, proof and claim row, with the durable snapshot.
    fn state(&self) -> (Vec<String>, SessionSnapshot) {
        let rows = self
            .store
            .immediate_transaction(|tx| {
                let mut rows = Vec::new();
                for sql in [
                    "SELECT quote(execution_id)||quote(state)||quote(receipt_json)||quote(journal_key) FROM workflow_git_attempts ORDER BY rowid",
                    "SELECT quote(attempt_id)||quote(owner)||quote(settled) FROM workflow_attempt_proofs ORDER BY rowid",
                    "SELECT quote(generation)||quote(phase)||quote(execution_id) FROM workflow_session_claims ORDER BY rowid",
                ] {
                    let mut statement = tx.connection().prepare(sql).unwrap();
                    let found = statement.query_map([], |row| row.get(0)).unwrap();
                    rows.extend(found.map(Result::<String, _>::unwrap));
                    rows.push(String::new());
                }
                Ok(rows)
            })
            .unwrap();
        (rows, self.store.load(&self.request.session_id).unwrap())
    }

    fn assert_dispatch_refused(&self) {
        let before = self.state();
        assert!(matches!(
            self.store.staged_git_attempt(&self.request, "owner"),
            Err(Error::InvocationConflict)
        ));
        assert_eq!(self.state(), before);
    }
}

#[test]
fn active_claim_stages_authorizes_and_settles() {
    let f = fixture(true);
    let claim = f.claim();
    let record = claim.stage_git_attempt(&f.request).unwrap();
    assert_eq!(
        f.store.staged_git_attempt(&f.request, "owner").unwrap(),
        record
    );
    claim
        .settle_git_attempt(&record, &f.running, &f.failed(), &GitDisposition::NoEffect)
        .unwrap();
    assert_eq!(f.store.load(&f.request.session_id).unwrap(), f.failed());
    assert!(f.store.staged_git_attempt(&f.request, "owner").is_err());
}

#[test]
fn fenced_claim_cannot_stage() {
    let f = fixture(true);
    let claim = f.claim();
    f.fence();
    let before = f.state();
    assert!(claim.stage_git_attempt(&f.request).is_err());
    assert_eq!(f.state(), before);
}

#[test]
fn fenced_claim_cannot_authorize_or_settle() {
    let f = fixture(true);
    let claim = f.claim();
    let record = claim.stage_git_attempt(&f.request).unwrap();
    f.fence();
    f.assert_dispatch_refused();
    let before = f.state();
    assert!(
        claim
            .settle_git_attempt(&record, &f.running, &f.failed(), &GitDisposition::NoEffect)
            .is_err()
    );
    assert_eq!(f.state(), before);
}

#[test]
fn stale_generation_cannot_stage_or_settle() {
    let f = fixture(true);
    let before = f.state();
    assert!(
        run(&f.store, |tx| stage_claimed(
            tx, &f.request, "owner", "stale"
        ))
        .is_err()
    );
    assert_eq!(f.state(), before);
    let record = f.claim().stage_git_attempt(&f.request).unwrap();
    let before = f.state();
    let settled = run(&f.store, |tx| {
        settle_claimed(
            tx,
            &record,
            "owner",
            &f.running,
            &f.failed(),
            &GitDisposition::NoEffect,
            "stale",
        )
    });
    assert!(settled.is_err());
    assert_eq!(f.state(), before);
}

#[test]
fn replacement_claim_of_another_execution_cannot_authorize() {
    let f = fixture(true);
    f.claim().stage_git_attempt(&f.request).unwrap();
    f.fence();
    f.execute(
        "INSERT INTO workflow_session_claims(session_id,generation,owner,phase,execution_id) VALUES('session','g2','owner','active','other')",
    );
    f.assert_dispatch_refused();
}

#[test]
fn unclaimed_attempt_is_refused_while_a_claim_row_is_live() {
    for phase in ["reserved", "active"] {
        let f = fixture(false);
        let record = f.store.stage_git_attempt(&f.request, "owner").unwrap();
        assert_eq!(
            f.store.staged_git_attempt(&f.request, "owner").unwrap(),
            record
        );
        f.execute(&format!(
            "INSERT INTO workflow_session_claims(session_id,generation,owner,phase,execution_id) VALUES('session','g1','owner','{phase}','execution')"
        ));
        f.assert_dispatch_refused();
    }
}

#[test]
fn claimed_settlement_requires_the_running_binding() {
    let f = fixture(true);
    let claim = f.claim();
    let record = claim.stage_git_attempt(&f.request).unwrap();
    let stopped = f.failed();
    attempt_proof::save_claimed(&f.store, &f.running, &stopped, "owner", "g1").unwrap();
    let before = f.state();
    assert!(matches!(
        claim.settle_git_attempt(&record, &stopped, &stopped, &GitDisposition::NoEffect),
        Err(Error::InvocationConflict)
    ));
    assert_eq!(f.state(), before);
}
