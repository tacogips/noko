use noko_events::{
    DispatchOutcome, EventDispatcher, EventEnvelope, EventRule,
    contract::DispatchFuture,
    sources::{
        registry::EventSource,
        webhooky_stream::{EventStreamRunner, WebhookySource},
    },
};
use noko_plugin::launcher::{EventStreamRequest, PluginLaunchError, StreamEnd, StreamExit};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

struct Fake {
    code: i32,
    count: AtomicUsize,
    burst: usize,
    deadline: bool,
}
impl EventStreamRunner for Fake {
    fn run(
        &self,
        request: EventStreamRequest,
        records: mpsc::Sender<Vec<u8>>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StreamExit, PluginLaunchError>> + Send>> {
        assert_eq!(request.arguments, ["--fetch-uuid", "id"]);
        let run = self.count.fetch_add(1, Ordering::SeqCst);
        let code = self.code;
        let burst = self.burst;
        let deadline = self.deadline;
        Box::pin(async move {
            if run > 0 {
                cancel.cancelled().await;
                return Err(PluginLaunchError::Cancelled);
            }
            for i in 0..burst {
                records
                    .send(
                        serde_json::to_vec(
                            &serde_json::json!({"t":i,"fetched":false,"payload":{"i":i}}),
                        )
                        .unwrap(),
                    )
                    .await
                    .unwrap();
            }
            Ok(StreamExit {
                exit_code: code,
                signaled: false,
                records: burst as u64,
                discarded_oversized: 0,
                end: if deadline {
                    StreamEnd::Deadline
                } else {
                    StreamEnd::Exited
                },
            })
        })
    }
}
#[derive(Default)]
struct Recording(Mutex<Vec<u64>>);
impl EventDispatcher for Recording {
    fn dispatch<'a>(&'a self, event: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(async move {
            tokio::time::sleep(Duration::from_millis(2)).await;
            self.0
                .lock()
                .unwrap()
                .push(event.payload["i"].as_u64().unwrap());
            Ok(DispatchOutcome::Dispatched {
                session_id: "fixture".into(),
            })
        })
    }
}
fn source(fake: Arc<Fake>) -> Arc<WebhookySource> {
    Arc::new(WebhookySource {
        id: "relay".into(),
        fetch_uuid: "id".into(),
        plugin: noko_plugin::manifest::PluginId::parse("webhooky").unwrap(),
        hook: "relay".into(),
        environment: vec![],
        network: false,
        include_fetched: false,
        read_only: false,
        receipts: None,
        event_root: None,
        runner: fake,
    })
}
fn rule() -> EventRule {
    EventRule {
        id: "rule".into(),
        source: "relay".into(),
        workflow: "workflow".into(),
        input_template: serde_json::json!({}),
    }
}
fn fake(code: i32, burst: usize, deadline: bool) -> Arc<Fake> {
    Arc::new(Fake {
        code,
        count: AtomicUsize::new(0),
        burst,
        deadline,
    })
}
#[tokio::test]
async fn fatal_exit_codes_do_not_restart() {
    for code in [2, 4] {
        let runner = fake(code, 0, false);
        assert!(
            source(runner.clone())
                .run(
                    vec![],
                    Arc::new(Recording::default()),
                    CancellationToken::new()
                )
                .await
                .is_err()
        );
        assert_eq!(runner.count.load(Ordering::SeqCst), 1);
    }
}
#[tokio::test]
async fn burst_is_drained_in_order_before_next_run() {
    let runner = fake(0, 100, false);
    let recording = Arc::new(Recording::default());
    let cancel = CancellationToken::new();
    let run = source(runner.clone()).run(vec![rule()], recording.clone(), cancel.clone());
    let watcher = async {
        tokio::time::timeout(Duration::from_secs(5), async {
            while runner.count.load(Ordering::SeqCst) < 2 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(run, watcher);
    result.unwrap();
    assert_eq!(*recording.0.lock().unwrap(), (0..100).collect::<Vec<_>>());
}
#[tokio::test]
async fn deadline_restarts_and_cancellation_stops() {
    let runner = fake(5, 0, true);
    let cancel = CancellationToken::new();
    let run = source(runner.clone()).run(vec![], Arc::new(Recording::default()), cancel.clone());
    let watcher = async {
        tokio::time::timeout(Duration::from_secs(2), async {
            while runner.count.load(Ordering::SeqCst) < 2 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(run, watcher);
    result.unwrap();
    assert_eq!(runner.count.load(Ordering::SeqCst), 2);
}

struct RequestRecorder(Mutex<Option<Vec<(String, String)>>>);
impl EventStreamRunner for RequestRecorder {
    fn run(
        &self,
        request: EventStreamRequest,
        _: mpsc::Sender<Vec<u8>>,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StreamExit, PluginLaunchError>> + Send>> {
        assert_eq!(request.arguments, ["--fetch-uuid", "id"]);
        *self.0.lock().unwrap() = Some(
            request
                .grant
                .environment
                .iter()
                .map(|(name, value)| (name.clone(), value.to_string()))
                .collect(),
        );
        Box::pin(async { Err(PluginLaunchError::GrantDenied) })
    }
}
#[tokio::test]
async fn request_carries_only_resolved_granted_environment() {
    use noko_events::sources::registry::resolve_webhooky_environment;
    use std::collections::BTreeMap;
    let frame = Some(Arc::new(BTreeMap::from([
        ("PATH".to_owned(), Some("synthetic-frame".to_owned())),
        ("OMITTED".to_owned(), None),
        (
            "UNGRANTED".to_owned(),
            Some("synthetic-ungranted".to_owned()),
        ),
    ])));
    let names = vec!["PATH".to_owned(), "OMITTED".to_owned()];
    let runner = Arc::new(RequestRecorder(Mutex::new(None)));
    let mut configured = Arc::try_unwrap(source(fake(4, 0, false))).ok().unwrap();
    configured.environment = resolve_webhooky_environment(&names, &frame);
    configured.runner = runner.clone();
    assert!(
        Arc::new(configured)
            .run(
                vec![],
                Arc::new(Recording::default()),
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert_eq!(
        *runner.0.lock().unwrap(),
        Some(vec![("PATH".to_owned(), "synthetic-frame".to_owned())])
    );
}

struct TimedRunner {
    runs: Mutex<Vec<tokio::time::Instant>>,
}
impl EventStreamRunner for TimedRunner {
    fn run(
        &self,
        _: EventStreamRequest,
        records: mpsc::Sender<Vec<u8>>,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StreamExit, PluginLaunchError>> + Send>> {
        let mut runs = self.runs.lock().unwrap();
        runs.push(tokio::time::Instant::now());
        let run = runs.len();
        Box::pin(async move {
            if run == 4 {
                records
                    .send(br#"{"t":1,"fetched":false,"payload":{}}"#.to_vec())
                    .await
                    .unwrap();
            }
            Ok(StreamExit {
                exit_code: 5,
                signaled: false,
                records: u64::from(run == 4),
                discarded_oversized: 0,
                end: StreamEnd::Exited,
            })
        })
    }
}
#[tokio::test(start_paused = true)]
async fn failures_back_off_and_productive_run_resets_delay() {
    let runner = Arc::new(TimedRunner {
        runs: Mutex::new(Vec::new()),
    });
    let mut configured = Arc::try_unwrap(source(fake(4, 0, false))).ok().unwrap();
    configured.runner = runner.clone();
    let cancel = CancellationToken::new();
    let task = tokio::spawn(Arc::new(configured).run(
        vec![],
        Arc::new(Recording::default()),
        cancel.clone(),
    ));
    tokio::task::yield_now().await;
    for (expected_count, seconds) in [(2, 1), (3, 2), (4, 4), (5, 1)] {
        tokio::time::advance(Duration::from_secs(seconds)).await;
        while runner.runs.lock().unwrap().len() < expected_count {
            tokio::task::yield_now().await;
        }
    }
    cancel.cancel();
    task.await.unwrap().unwrap();
    let runs = runner.runs.lock().unwrap();
    let elapsed: Vec<_> = runs
        .iter()
        .map(|time| time.duration_since(runs[0]))
        .collect();
    assert_eq!(elapsed, [0, 1, 3, 7, 8].map(Duration::from_secs));
}
