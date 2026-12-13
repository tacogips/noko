//! A call-free run launches under a durable claim, so a stopped process can be
//! resumed. A killed process is simulated by dropping the whole runtime that
//! drives the run: the step is cancelled at its next await point, and the claim
//! and attempt proof stay as the dead process left them.
use super::*;
use async_graphql::{EmptySubscription, Request, Schema};
use noko_graphql::execution::{ExecutionMutation, ExecutionQuery, ResumeSessionInput};
use noko_retention::exec_lock::SessionExecutionLockRegistry;
use noko_sqlitex::turso::params;
use std::time::Duration;

struct Host {
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
    registry: Arc<SessionExecutionLockRegistry>,
}

impl Host {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!("noko-callfree-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = root.canonicalize().unwrap();
        let locks = root.join("locks");
        std::fs::create_dir(&locks).unwrap();
        let registry = Arc::new(SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&locks, true, None).unwrap(),
            root.join("runtime-message-log.sqlite"),
        ));
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        Self {
            root,
            store,
            registry,
        }
    }

    /// A provider over this host whose sleep step lasts `wait_seconds`.
    fn provider(
        &self,
        wait_seconds: u64,
        started: Option<oneshot::Sender<String>>,
    ) -> Arc<SqliteExecutionProvider> {
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let factory = Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(started))),
            wait_seconds,
        });
        Arc::new(
            SqliteExecutionProvider::new(self.store.clone(), factory, clock)
                .with_execution_locks(self.registry.clone()),
        )
    }

    fn load(&self, id: &SessionId) -> SessionSnapshot {
        self.store
            .load_owned_snapshot(id, "owner")
            .unwrap()
            .unwrap()
            .1
    }

    fn count(&self, query: &str, id: &SessionId) -> i64 {
        self.store
            .immediate_transaction(|tx| {
                tx.connection()
                    .query_row(query, params![id.as_str()], |row| row.get(0))
                    .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
            })
            .unwrap()
    }

    /// Launch a run whose sleep step lasts an hour, wait until the step is
    /// running, then kill the process that drives it.
    async fn killed_in_sleep(&self) -> SessionId {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let (tx, rx) = oneshot::channel();
        let provider = self.provider(3600, Some(tx));
        runtime.spawn(async move {
            let _ = provider
                .execute_workflow(&principal("owner"), input())
                .await;
        });
        let id = SessionId::new(rx.await.unwrap()).unwrap();
        let running = |snapshot: &SessionSnapshot| {
            snapshot.executions.last().is_some_and(|execution| {
                execution.step_id.as_str() == "wait"
                    && execution.status == noko_session::ExecutionStatus::Running
            })
        };
        tokio::time::timeout(Duration::from_secs(60), async {
            while !running(&self.load(&id)) {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the sleep step must start");
        // The kill: every task of the process stops where it is.
        runtime.shutdown_background();
        tokio::time::sleep(Duration::from_millis(100)).await;
        id
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn resume(id: &SessionId) -> ResumeSessionInput {
    ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.to_string(),
        manager_session_id: None,
    }
}

const CLAIMED: &str = "SELECT COUNT(*) FROM workflow_claim_protocol WHERE session_id=?1";
const LIVE_CLAIMS: &str =
    "SELECT COUNT(*) FROM workflow_session_claims WHERE session_id=?1 AND phase != 'released'";
const UNSETTLED: &str =
    "SELECT COUNT(*) FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0";

#[tokio::test]
async fn a_call_free_sleep_run_is_claimed_and_resumes_after_a_kill() {
    let host = Host::new();
    let id = host.killed_in_sleep().await;
    // Claimed at launch, and the dead process left its claim and proof behind.
    assert_eq!(host.count(CLAIMED, &id), 1);
    assert_eq!(host.count(LIVE_CLAIMS, &id), 1);
    assert_eq!(host.count(UNSETTLED, &id), 1);
    let before = host.load(&id);
    assert_eq!(before.status, SessionStatus::Running);
    assert_eq!(before.executions.len(), 2);

    let resumed = host
        .provider(0, None)
        .resume_session(&principal("owner"), resume(&id))
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    let after = host.load(&id);
    assert_eq!(after.status, SessionStatus::Completed);
    // The finished step did not run again; the interrupted sleep is kept in the
    // history, marked, and ran again. A sleep has no effect, so no operator
    // was needed.
    assert_eq!(after.executions[0], before.executions[0]);
    let steps: Vec<_> = after
        .executions
        .iter()
        .map(|entry| (entry.step_id.to_string(), entry.status))
        .collect();
    assert_eq!(
        steps,
        [
            ("start".to_owned(), noko_session::ExecutionStatus::Completed),
            ("wait".to_owned(), noko_session::ExecutionStatus::Cancelled),
            ("wait".to_owned(), noko_session::ExecutionStatus::Completed),
        ]
    );
    assert!(
        after.executions[1]
            .metadata
            .get(noko_session::INTERRUPTION_ACKNOWLEDGEMENT_KEY)
            .is_some()
    );
    let reason = after.recovery_lineage.unwrap().reason.unwrap();
    assert!(reason.contains("no effect outside the session"), "{reason}");
    assert_eq!(host.count(UNSETTLED, &id), 0);
    assert_eq!(host.count(LIVE_CLAIMS, &id), 0);
    // A finished run is reported, not re-executed.
    let again = host
        .provider(0, None)
        .resume_session(&principal("owner"), resume(&id))
        .await
        .unwrap();
    assert_eq!(again.status.as_deref(), Some("completed"));
    assert_eq!(host.load(&id).executions.len(), 3);
}

/// Acknowledge through a GraphQL document, twice: the second acknowledged
/// resume records its own reason in the run's recovery lineage.
#[tokio::test]
async fn a_graphql_acknowledged_resume_updates_the_lineage_reason_each_time() {
    let host = Host::new();
    let id = host.killed_in_sleep().await;
    let first = host.load(&id).executions[1].execution_id.clone();
    // The first resume is killed in the sleep again.
    let second_kill = {
        let provider = host.provider(3600, None);
        let schema = Schema::build(
            ExecutionQuery(provider.clone()),
            ExecutionMutation(provider),
            EmptySubscription,
        )
        .finish();
        let query = ack_query(&id, &first);
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        runtime.spawn(async move {
            let _ = schema
                .execute(Request::new(query).data(principal("owner")))
                .await;
        });
        tokio::time::timeout(Duration::from_secs(60), async {
            while host.load(&id).executions.len() < 3
                || host.load(&id).executions[2].status != noko_session::ExecutionStatus::Running
            {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("the acknowledged step must run again");
        runtime.shutdown_background();
        tokio::time::sleep(Duration::from_millis(100)).await;
        host.load(&id).executions[2].execution_id.clone()
    };
    let lineage = host.load(&id).recovery_lineage.unwrap();
    assert!(lineage.reason.unwrap().contains(first.as_str()));

    let provider = host.provider(0, None);
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    // Naming an execution that did not stop is refused and changes nothing.
    let stale = schema
        .execute(Request::new(ack_query(&id, &first)).data(principal("owner")))
        .await;
    assert!(!stale.errors.is_empty());
    assert_eq!(host.load(&id).status, SessionStatus::Running);
    let response = schema
        .execute(Request::new(ack_query(&id, &second_kill)).data(principal("owner")))
        .await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap()["resumeSession"]["status"],
        "completed"
    );
    let after = host.load(&id);
    assert_eq!(after.status, SessionStatus::Completed);
    let reason = after.recovery_lineage.unwrap().reason.unwrap();
    assert!(reason.contains(second_kill.as_str()), "{reason}");
    assert!(!reason.contains(first.as_str()), "{reason}");
}

fn ack_query(id: &SessionId, execution: &noko_session::ExecutionId) -> String {
    format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}, \
         options: {{acknowledgeInterruptedExecutions: [\"{}\"]}}) {{ sessionId status }} }}",
        id.as_str(),
        execution.as_str()
    )
}

/// A Work attempt ends only through its own lease and report lifecycle: a
/// resume of a Work-owned run whose step stopped refuses without settling the
/// step or fencing the Work claim.
#[tokio::test]
async fn a_work_owned_interrupted_session_is_not_resumed() {
    let host = Host::new();
    let id = host.killed_in_sleep().await;
    // Mark the dead run as admitted by Work.
    host.store
        .immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE workflow_execution_admissions SET admission_json = \
                     CAST(json_set(CAST(admission_json AS TEXT), '$.kind', 'workAttempt') AS BLOB) \
                     WHERE session_id=?1",
                    params![id.as_str()],
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))?;
            Ok(())
        })
        .unwrap();
    let before = host.load(&id);
    let provider = host.provider(0, None);
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let unacknowledged = provider
        .resume_session(&principal("owner"), resume(&id))
        .await;
    assert!(unacknowledged.is_err());
    let acknowledged = schema
        .execute(
            Request::new(ack_query(&id, &before.executions[1].execution_id))
                .data(principal("owner")),
        )
        .await;
    assert!(!acknowledged.errors.is_empty());
    assert_eq!(host.load(&id), before);
    assert_eq!(host.count(UNSETTLED, &id), 1);
    assert_eq!(host.count(LIVE_CLAIMS, &id), 1);
}

/// A call-free rerun launches claimed like a fresh run, so that the destination
/// can be resumed after a crash.
#[tokio::test]
async fn a_call_free_rerun_launches_claimed() {
    use noko_graphql::execution::RerunSessionInput;
    let host = Host::new();
    let provider = host.provider(0, None);
    let first = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(first.status, "completed");
    let source = SessionId::new(first.session_id).unwrap();
    let rerun = provider
        .rerun_session(
            &principal("owner"),
            RerunSessionInput {
                workflow_id: "fixture".into(),
                session_id: source.to_string(),
                step_id: "wait".into(),
                manager_session_id: None,
            },
        )
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(rerun.status.as_deref(), Some("completed"));
    let destination = SessionId::new(rerun.session_id.unwrap()).unwrap();
    assert_ne!(destination, source);
    assert_eq!(host.count(CLAIMED, &destination), 1);
    assert_eq!(host.count(UNSETTLED, &destination), 0);
    assert_eq!(host.count(LIVE_CLAIMS, &destination), 0);
}
