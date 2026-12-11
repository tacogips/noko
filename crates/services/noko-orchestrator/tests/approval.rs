use noko_clock::{Clock, FakeClock, SystemClock};
use noko_orchestrator::{
    approval::{
        ApprovalAuthority, ApprovalDecision, ApprovalError, PersonaApprovalFlags, ProposalDecision,
        ProposalStatus,
    },
    caps::{
        ApprovalIssuer, ApprovalToken, Executor, LaunchDigest, LaunchInputs, ResolvedLaunchPlan,
        WorkflowOrigin, WorkspaceSnapshot,
    },
    db,
    ids::{AttemptId, DroneId, ProposalId},
};
use noko_tasks::{TopicId, TopicSandboxCeiling};
use serde_json::json;
use std::time::Duration;

fn plan(origin: WorkflowOrigin, mutating: bool) -> ResolvedLaunchPlan {
    let definition = json!({"nodes":[{"id":"one","kind":"agent","agentSandbox":if mutating {"workspace-write"} else {"read-only"},"agentToolPolicy":{"preset":"none"}}]});
    let hash = ring::digest::digest(
        &ring::digest::SHA256,
        &serde_json::to_vec(&{
            // Match the production canonical (key-sorted) definition digest.
            let mut canonical = definition.clone();
            canonical.sort_all_objects();
            canonical
        })
        .unwrap(),
    );
    let sha = hash
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let inputs = LaunchInputs {
        payloads: Default::default(),
        workflow_sha256: sha,
        params: json!({"input":"a"}),
        workspace_snapshot: WorkspaceSnapshot::None,
        executor: Executor::Local,
        effective_policy: TopicSandboxCeiling::default(),
    };
    ResolvedLaunchPlan {
        drone_id: DroneId::try_from(uuid::Uuid::now_v7()).unwrap(),
        attempt: AttemptId::try_from(1).unwrap(),
        topic: TopicId::new("topic:test").unwrap(),
        origin,
        payloads: Default::default(),
        definition: definition.clone(),
        definition_sha256: inputs.workflow_sha256.clone(),
        params: inputs.params.clone(),
        caps: noko_orchestrator::resolver::derive_caps(&definition),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: inputs.effective_policy.clone(),
        workspace: inputs.workspace_snapshot.clone(),
        executor: inputs.executor.clone(),
        previous_outputs: vec![],
        digest: LaunchDigest::compute(&inputs).unwrap(),
    }
}
fn setup(clock: &dyn Clock) -> (tempfile::TempDir, ApprovalAuthority<'_>) {
    let dir = tempfile::tempdir().unwrap();
    let db = db::open(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private/orchestrator.sqlite"),
        clock,
    )
    .unwrap();
    (
        dir,
        ApprovalAuthority::new(db, clock, noko_redact::Redactor::new()),
    )
}
fn proposal(
    auth: &mut ApprovalAuthority<'_>,
    p: &ResolvedLaunchPlan,
) -> noko_orchestrator::ids::ProposalId {
    match auth.evaluate(p, &PersonaApprovalFlags::default()).unwrap() {
        ApprovalDecision::HumanRequired(id) => id,
        other => panic!("unexpected {other:?}"),
    }
}
#[test]
fn readonly_needs_no_approval() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Generated, false);
    assert_eq!(
        auth.evaluate(&p, &Default::default()).unwrap(),
        ApprovalDecision::NotRequired
    );
    assert!(auth.verify_at_launch(&p, None).is_ok());
}
#[test]
fn generated_mutation_requires_human() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Generated, true);
    let id = proposal(&mut auth, &p);
    let token = auth
        .decide(id, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    assert_eq!(token.issuer, ApprovalIssuer::Human);
    assert!(auth.verify_at_launch(&p, Some(&token)).is_ok());
}
#[test]
fn registered_mutation_auto_issued_policy() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Registered, true);
    let ApprovalDecision::AutoIssued(token) = auth.evaluate(&p, &Default::default()).unwrap()
    else {
        panic!("expected policy token")
    };
    assert_eq!(token.issuer, ApprovalIssuer::Policy);
    assert!(auth.verify_at_launch(&p, Some(&token)).is_ok());
}
#[test]
fn archetype_mutation_requires_human_by_default() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    proposal(&mut auth, &plan(WorkflowOrigin::Archetype, true));
}
#[test]
fn approval_bound_to_digest_drift_rejected() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let mut p = plan(WorkflowOrigin::Generated, true);
    let id = proposal(&mut auth, &p);
    let token = auth
        .decide(id, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    p.params = json!({"input":"changed"});
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Drift)
    ));
}
#[test]
fn proposal_decided_once() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Generated, true);
    let id = proposal(&mut auth, &p);
    auth.decide(id, ProposalDecision::Reject, clock.now())
        .unwrap();
    assert!(matches!(
        auth.decide(id, ProposalDecision::Approve, clock.now()),
        Err(ApprovalError::AlreadyDecided)
    ));
    assert_eq!(auth.proposal(id).unwrap().status, ProposalStatus::Rejected);
}
#[test]
fn revoked_token_blocks_launch() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Generated, true);
    let id = proposal(&mut auth, &p);
    let token = auth
        .decide(id, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    auth.revoke(&token).unwrap();
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Denied)
    ));
}
#[test]
fn human_reapproval_creates_a_new_grant() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Generated, true);
    let first = proposal(&mut auth, &p);
    let token = auth
        .decide(first, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    auth.revoke(&token).unwrap();
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Denied)
    ));
    let second = proposal(&mut auth, &p);
    let renewed = auth
        .decide(second, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    assert_ne!(token.grant_id, renewed.grant_id);
    assert!(auth.verify_at_launch(&p, Some(&renewed)).is_ok());
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Denied)
    ));
}

#[test]
fn revoked_policy_grant_requires_human_approval() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Registered, true);
    let ApprovalDecision::AutoIssued(token) = auth.evaluate(&p, &Default::default()).unwrap()
    else {
        panic!("expected policy token")
    };
    auth.revoke(&token).unwrap();
    let id = proposal(&mut auth, &p);
    let human = auth
        .decide(id, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    assert_eq!(human.issuer, ApprovalIssuer::Human);
    assert!(auth.verify_at_launch(&p, Some(&human)).is_ok());
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Denied)
    ));
}
#[test]
fn proposal_expires_after_24h() {
    let clock = FakeClock::new(SystemClock.now());
    let (_dir, mut auth) = setup(&clock);
    let p = plan(WorkflowOrigin::Generated, true);
    let id = proposal(&mut auth, &p);
    clock.advance(Duration::from_secs(24 * 60 * 60));
    assert_eq!(auth.proposal(id).unwrap().status, ProposalStatus::Expired);
    assert!(matches!(
        auth.decide(id, ProposalDecision::Approve, clock.now()),
        Err(ApprovalError::Expired)
    ));
    assert_eq!(auth.proposal(id).unwrap().status, ProposalStatus::Expired);
}

#[test]
fn altered_definition_and_caps_are_rejected() {
    let clock = SystemClock;
    let (_dir, mut auth) = setup(&clock);
    let mut p = plan(WorkflowOrigin::Generated, true);
    let id = proposal(&mut auth, &p);
    let token = auth
        .decide(id, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    p.caps.writes_workspace = false;
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Drift)
    ));
    p.caps.writes_workspace = true;
    p.definition["nodes"][0]["agentSandbox"] = json!("read-only");
    assert!(matches!(
        auth.verify_at_launch(&p, Some(&token)),
        Err(ApprovalError::Drift)
    ));
}

#[test]
fn version_six_migrates_origin_and_rejects_legacy_grants() {
    let clock = SystemClock;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/legacy.sqlite");
    drop(db::open(&path, &clock).unwrap());
    std::fs::remove_file(&path).unwrap();
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE drone_events (id INTEGER PRIMARY KEY, drone TEXT NOT NULL, attempt INTEGER NOT NULL, event_json TEXT NOT NULL); CREATE TABLE proposals (proposal_id TEXT PRIMARY KEY, drone_id TEXT NOT NULL, digest TEXT NOT NULL, preview_json TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL, decided_at INTEGER); CREATE TABLE approval_tokens (digest TEXT NOT NULL, issuer TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(digest,issuer)); PRAGMA user_version=6;").unwrap();
    let registered = plan(WorkflowOrigin::Registered, true);
    let proposal_id = ProposalId::try_from(uuid::Uuid::now_v7()).unwrap();
    conn.execute(
        "INSERT INTO approval_tokens VALUES (?1,'Human',0)",
        [&registered.digest.0],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO proposals VALUES (?1,?2,?3,'{}','Pending',?4,NULL)",
        rusqlite::params![
            proposal_id.to_string(),
            registered.drone_id.to_string(),
            registered.digest.0,
            clock.now().timestamp()
        ],
    )
    .unwrap();
    drop(conn);
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let db = db::open(&path, &clock).unwrap();
    let origin: String = db
        .connection()
        .query_row("SELECT origin FROM approval_tokens", [], |r| r.get(0))
        .unwrap();
    assert_eq!(origin, "Generated");
    let revoked: bool = db
        .connection()
        .query_row("SELECT revoked FROM approval_tokens", [], |r| r.get(0))
        .unwrap();
    assert!(revoked);
    let grant_id: String = db
        .connection()
        .query_row("SELECT grant_id FROM approval_tokens", [], |r| r.get(0))
        .unwrap();
    let legacy = ApprovalToken {
        grant_id,
        digest: registered.digest.clone(),
        revoked: false,
        issuer: ApprovalIssuer::Human,
    };
    let mut authority = ApprovalAuthority::new(db, &clock, noko_redact::Redactor::new());
    let mut generated = registered.clone();
    generated.origin = WorkflowOrigin::Generated;
    assert!(matches!(
        authority.verify_at_launch(&generated, Some(&legacy)),
        Err(ApprovalError::Denied)
    ));
    let approved = authority
        .decide(proposal_id, ProposalDecision::Approve, clock.now())
        .unwrap()
        .unwrap();
    assert_eq!(approved.issuer, ApprovalIssuer::Human);
    assert_ne!(approved.grant_id, legacy.grant_id);
    assert!(matches!(
        authority.verify_at_launch(&generated, Some(&legacy)),
        Err(ApprovalError::Denied)
    ));
    assert!(
        authority
            .verify_at_launch(&generated, Some(&approved))
            .is_ok()
    );
    assert!(matches!(
        authority.verify_at_launch(&registered, Some(&approved)),
        Err(ApprovalError::Denied)
    ));
    authority.revoke(&approved).unwrap();
    assert!(matches!(
        authority.verify_at_launch(&generated, Some(&approved)),
        Err(ApprovalError::Denied)
    ));
}

#[test]
fn concurrent_policy_evaluations_share_one_grant_and_revocation() {
    use std::sync::{Arc, Barrier};
    let dir = tempfile::tempdir().unwrap();
    let path = Arc::new(
        dir.path()
            .canonicalize()
            .unwrap()
            .join("private/shared.sqlite"),
    );
    let clock = SystemClock;
    drop(db::open(&path, &clock).unwrap());
    let barrier = Arc::new(Barrier::new(8));
    let mut workers = Vec::new();
    for _ in 0..8 {
        let path = Arc::clone(&path);
        let barrier = Arc::clone(&barrier);
        workers.push(std::thread::spawn(move || {
            let clock = SystemClock;
            let db = db::open(&path, &clock).unwrap();
            let mut authority = ApprovalAuthority::new(db, &clock, noko_redact::Redactor::new());
            let plan = plan(WorkflowOrigin::Registered, true);
            barrier.wait();
            let ApprovalDecision::AutoIssued(token) =
                authority.evaluate(&plan, &Default::default()).unwrap()
            else {
                panic!("expected policy grant")
            };
            token
        }));
    }
    let tokens: Vec<_> = workers
        .into_iter()
        .map(|worker| worker.join().unwrap())
        .collect();
    assert!(
        tokens
            .iter()
            .all(|token| token.grant_id == tokens[0].grant_id)
    );
    let db = db::open(&path, &clock).unwrap();
    let mut authority = ApprovalAuthority::new(db, &clock, noko_redact::Redactor::new());
    authority.revoke(&tokens[0]).unwrap();
    let plan = plan(WorkflowOrigin::Registered, true);
    assert!(matches!(
        authority.evaluate(&plan, &Default::default()).unwrap(),
        ApprovalDecision::HumanRequired(_)
    ));
    for token in &tokens {
        assert!(matches!(
            authority.verify_at_launch(&plan, Some(token)),
            Err(ApprovalError::Denied)
        ));
    }
}

#[test]
fn policy_insert_and_lookup_hold_one_write_transaction() {
    use rusqlite::functions::FunctionFlags;
    use std::sync::{Arc, Mutex, mpsc};
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private/atomic.sqlite");
    let clock = SystemClock;
    let db = db::open(&path, &clock).unwrap();
    // Interpose on the lookup, after the insert statement has completed. This
    // makes the exact gap observable without adding a hook to production code.
    db.connection().execute_batch("ALTER TABLE approval_tokens RENAME TO token_storage;
        CREATE VIEW approval_tokens AS SELECT grant_id, digest, issuer, origin, pause_lookup(revoked) AS revoked FROM token_storage;
        CREATE TRIGGER token_insert INSTEAD OF INSERT ON approval_tokens BEGIN
            INSERT OR IGNORE INTO token_storage(grant_id,digest,issuer,origin,revoked)
            VALUES (NEW.grant_id,NEW.digest,NEW.issuer,NEW.origin,COALESCE(NEW.revoked,0));
        END;").unwrap();
    let (entered_tx, entered_rx) = mpsc::channel();
    let (resume_tx, resume_rx) = mpsc::channel();
    let resume_rx = Arc::new(Mutex::new(resume_rx));
    db.connection()
        .create_scalar_function(
            "pause_lookup",
            1,
            FunctionFlags::SQLITE_UTF8,
            move |context| {
                entered_tx.send(()).unwrap();
                resume_rx.lock().unwrap().recv().unwrap();
                context.get::<bool>(0)
            },
        )
        .unwrap();
    let worker = std::thread::spawn(move || {
        let clock = SystemClock;
        let mut authority = ApprovalAuthority::new(db, &clock, noko_redact::Redactor::new());
        authority
            .evaluate(&plan(WorkflowOrigin::Registered, true), &Default::default())
            .unwrap()
    });
    entered_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let other = rusqlite::Connection::open(&path).unwrap();
    other.busy_timeout(Duration::from_millis(100)).unwrap();
    let attempt = other.execute("UPDATE token_storage SET revoked=1", []);
    resume_tx.send(()).unwrap();
    let decision = worker.join().unwrap();
    assert!(
        matches!(attempt, Err(rusqlite::Error::SqliteFailure(ref e, _)) if e.code == rusqlite::ErrorCode::DatabaseBusy)
    );
    assert!(matches!(decision, ApprovalDecision::AutoIssued(_)));
}
