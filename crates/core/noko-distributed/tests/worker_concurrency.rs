//! `WorkerLoop` runs up to `capacity` claims at once and drains them on exit.
use std::{sync::Arc, time::Duration};

use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::{Job, JobRequest, JobStatus, NodeRequest},
    worker::{WorkerExecutor, WorkerLoop, WorkerNodeExecutor},
};
use noko_fsafe::Root;
use noko_session::contracts::{AdapterFuture, NodeOutcome};
use serde_json::{Value, json};
use tokio::{sync::watch, task::JoinHandle};
use tokio_util::sync::CancellationToken;

/// Upper bound on any single wait; reaching it means the test has failed.
const BOUND: Duration = Duration::from_secs(20);

#[derive(Debug, Default, Clone, Copy)]
struct Counts {
    in_flight: usize,
    max_in_flight: usize,
    cancelled: usize,
    panicked: usize,
}

/// Holds every execution until released or cancelled.
struct Gate {
    counts: watch::Sender<Counts>,
    release: CancellationToken,
}

impl WorkerNodeExecutor for Gate {
    fn execute_node<'a>(
        &'a self,
        _: &'a Root,
        _: &'a NodeRequest,
        _: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome> {
        unreachable!("only raw jobs are enqueued")
    }

    fn execute_raw<'a>(
        &'a self,
        _: &'a Root,
        request: &'a Value,
        cancel: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if request.get("panic").is_some() {
                self.counts.send_modify(|c| c.panicked += 1);
                panic!("intentional executor panic");
            }
            self.counts.send_modify(|c| {
                c.in_flight += 1;
                c.max_in_flight = c.max_in_flight.max(c.in_flight);
            });
            tokio::select! {
                () = self.release.cancelled() => {}
                () = cancel.cancelled() => self.counts.send_modify(|c| c.cancelled += 1),
            }
            self.counts.send_modify(|c| c.in_flight -= 1);
            Ok(NodeOutcome {
                output: Value::Null,
            })
        })
    }
}

struct Harness {
    controller: Arc<FileJobController>,
    gate: Arc<Gate>,
    cancel: CancellationToken,
    run: JoinHandle<Result<(), ControllerError>>,
    _temp: tempfile::TempDir,
}

async fn start(capacity: u32, requests: &[Value]) -> Harness {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = Arc::new(FileJobController::open(
        path.join("jobs.json"),
        clock.clone(),
        Default::default(),
    ));
    for (index, request) in requests.iter().enumerate() {
        controller
            .enqueue(
                &format!("session/{index}"),
                JobRequest::Raw(request.clone()),
            )
            .await
            .unwrap();
    }
    let gate = Arc::new(Gate {
        counts: watch::Sender::new(Counts::default()),
        release: CancellationToken::new(),
    });
    let worker = WorkerLoop {
        controller: controller.clone(),
        executor: Arc::new(WorkerExecutor {
            node_executor: Some(gate.clone()),
            ..Default::default()
        }),
        workspace_root: Arc::new(WorkerExecutor::open_workspace(&path).unwrap()),
        clock,
        worker_id: "worker".into(),
        capacity,
        lease_duration: Duration::from_secs(60),
    };
    let cancel = CancellationToken::new();
    let token = cancel.clone();
    let run = tokio::spawn(async move { worker.run(token).await });
    Harness {
        controller,
        gate,
        cancel,
        run,
        _temp: temp,
    }
}

impl Harness {
    async fn wait_counts(&self, predicate: impl FnMut(&Counts) -> bool) -> Counts {
        let mut receiver = self.gate.counts.subscribe();
        *tokio::time::timeout(BOUND, receiver.wait_for(predicate))
            .await
            .expect("executor state was not reached")
            .unwrap()
    }

    async fn wait_jobs(&self, predicate: impl Fn(&[Job]) -> bool) -> Vec<Job> {
        tokio::time::timeout(BOUND, async {
            loop {
                let jobs = self.controller.list_jobs().await.unwrap();
                if predicate(&jobs) {
                    return jobs;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("job state was not reached")
    }

    async fn join(&mut self) -> Result<(), ControllerError> {
        tokio::time::timeout(BOUND, &mut self.run)
            .await
            .expect("worker did not return")
            .unwrap()
    }
}

fn with_status(jobs: &[Job], status: JobStatus) -> usize {
    jobs.iter().filter(|job| job.status == status).count()
}

#[tokio::test(flavor = "multi_thread")]
async fn capacity_bounds_concurrent_claims() {
    let mut harness = start(3, &vec![json!({}); 5]).await;
    harness.wait_counts(|c| c.in_flight == 3).await;
    let jobs = harness.controller.list_jobs().await.unwrap();
    assert_eq!(with_status(&jobs, JobStatus::Leased), 3);
    assert_eq!(with_status(&jobs, JobStatus::Queued), 2);

    harness.gate.release.cancel();
    harness
        .wait_jobs(|jobs| with_status(jobs, JobStatus::Succeeded) == 5)
        .await;
    harness.cancel.cancel();
    harness.join().await.unwrap();
    assert_eq!(harness.gate.counts.borrow().max_in_flight, 3);
}

#[tokio::test(flavor = "multi_thread")]
async fn cancellation_stops_every_in_flight_claim() {
    let mut harness = start(3, &vec![json!({}); 4]).await;
    harness.wait_counts(|c| c.in_flight == 3).await;
    harness.cancel.cancel();
    harness.join().await.unwrap();

    let counts = *harness.gate.counts.borrow();
    assert_eq!((counts.cancelled, counts.in_flight), (3, 0));
    let jobs = harness.controller.list_jobs().await.unwrap();
    assert_eq!(with_status(&jobs, JobStatus::Cancelled), 3);
    assert_eq!(with_status(&jobs, JobStatus::Queued), 1);
    assert!(
        jobs.iter()
            .filter(|job| job.status == JobStatus::Cancelled)
            .all(|job| job.stopped_at.is_some())
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn panicking_claim_is_fatal_but_lets_siblings_finish() {
    let mut harness = start(2, &[json!({}), json!({"panic": true})]).await;
    harness
        .wait_counts(|c| c.in_flight == 1 && c.panicked == 1)
        .await;
    // The worker cannot return while its sibling claim is still executing.
    assert!(!harness.run.is_finished());

    harness.gate.release.cancel();
    let error = harness.join().await.unwrap_err();
    assert!(matches!(error, ControllerError::Store(_)), "{error:?}");
    assert_eq!(harness.gate.counts.borrow().cancelled, 0);
    let jobs = harness.controller.list_jobs().await.unwrap();
    let sibling = jobs.iter().find(|job| job.id == "session/0").unwrap();
    assert_eq!(sibling.status, JobStatus::Succeeded);
}
