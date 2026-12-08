use super::*;
use crate::{EventEnvelope, contract::DispatchFuture};
use std::{collections::VecDeque, future::Future, pin::Pin, sync::Mutex};
use tokio::task::JoinHandle;

/// How one scripted run behaves.
#[derive(Clone, Copy)]
enum Step {
    FailNow,
    FailAfter(Duration),
    Hang,
}

#[derive(Default)]
struct Script {
    steps: Mutex<VecDeque<Step>>,
    started: Mutex<Vec<Instant>>,
}
impl Script {
    fn new(steps: &[Step]) -> Arc<Self> {
        Arc::new(Self {
            steps: Mutex::new(steps.iter().copied().collect()),
            started: Mutex::default(),
        })
    }
    /// Offsets of every run from `origin`, in whole seconds.
    fn starts(&self, origin: Instant) -> Vec<u64> {
        self.started
            .lock()
            .unwrap()
            .iter()
            .map(|at| at.duration_since(origin).as_secs())
            .collect()
    }
}
struct Scripted(Arc<Script>);
impl EventSource for Scripted {
    fn run(
        self: Arc<Self>,
        _: Vec<EventRule>,
        _: Arc<dyn EventDispatcher>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), EventError>> + Send>> {
        Box::pin(async move {
            self.0.started.lock().unwrap().push(Instant::now());
            let step = self.0.steps.lock().unwrap().pop_front();
            let failure = || Err(EventError::Invalid("scripted failure".into()));
            match step.unwrap_or(Step::Hang) {
                Step::FailNow => failure(),
                Step::FailAfter(after) => {
                    tokio::time::sleep(after).await;
                    failure()
                }
                Step::Hang => {
                    cancel.cancelled().await;
                    Ok(())
                }
            }
        })
    }
}
struct Ignore;
impl EventDispatcher for Ignore {
    fn dispatch<'a>(&'a self, _: &'a EventEnvelope, _: &'a EventRule) -> DispatchFuture<'a> {
        Box::pin(std::future::pending())
    }
}

fn chat() -> EventSourceSpec {
    EventSourceSpec::Telegram {
        id: "chat".into(),
        base_url: "https://example.invalid".into(),
        token_env: "CHAT_TOKEN".into(),
        cursor_path: "cursor".into(),
        overlap_policy: None,
    }
}
fn webhooky() -> EventSourceSpec {
    serde_json::from_value(serde_json::json!({
        "kind":"webhooky","id":"relay","fetch_uuid":"id","env":["GRANTED"]
    }))
    .unwrap()
}
fn environment(name: &str, value: &str) -> Environment {
    Some(Arc::new(BTreeMap::from([(
        name.to_owned(),
        Some(value.to_owned()),
    )])))
}

struct Running {
    updates: watch::Sender<Environment>,
    cancel: CancellationToken,
    task: JoinHandle<Result<(), String>>,
    origin: Instant,
}
impl Running {
    fn start(spec: EventSourceSpec, script: &Arc<Script>, build: Option<Build>) -> Self {
        let (updates, receiver) = watch::channel(None);
        let cancel = CancellationToken::new();
        let rebuilt = script.clone();
        let supervision = Supervision {
            spec,
            rules: vec![],
            dispatcher: Arc::new(Ignore),
            cancel: cancel.clone(),
            updates: receiver,
            build: build
                .unwrap_or_else(|| Arc::new(move |_| Ok(Arc::new(Scripted(rebuilt.clone())) as _))),
        };
        let source = Arc::new(Scripted(script.clone()));
        Self {
            updates,
            cancel,
            origin: Instant::now(),
            task: tokio::spawn(supervision.run(source, None)),
        }
    }
    async fn stop(self) {
        self.cancel.cancel();
        self.task.await.unwrap().unwrap();
    }
}
async fn advance(seconds: u64) {
    tokio::time::sleep(Duration::from_secs(seconds)).await;
}

#[test]
fn backoff_doubles_to_a_ceiling_and_resets() {
    let mut backoff = RestartBackoff::default();
    let delays: Vec<_> = (0..9)
        .map(|_| backoff.delay_after_failure(Duration::ZERO).as_secs())
        .collect();
    assert_eq!(delays, [1, 2, 4, 8, 16, 32, 60, 60, 60]);
    assert_eq!(backoff.delay_after_failure(HEALTHY_RUN).as_secs(), 1);
    assert_eq!(
        backoff
            .delay_after_failure(HEALTHY_RUN - Duration::from_millis(1))
            .as_secs(),
        2
    );
    backoff.reset();
    assert_eq!(backoff.delay_after_failure(Duration::ZERO).as_secs(), 1);
}

#[tokio::test(start_paused = true)]
async fn failed_runs_restart_with_growing_delays() {
    let script = Script::new(&[Step::FailNow, Step::FailNow, Step::FailNow]);
    let running = Running::start(chat(), &script, None);
    advance(30).await;
    assert_eq!(script.starts(running.origin), [0, 1, 3, 7]);
    running.stop().await;
}

#[tokio::test(start_paused = true)]
async fn a_healthy_run_forgets_earlier_failures() {
    let script = Script::new(&[Step::FailNow, Step::FailNow, Step::FailAfter(HEALTHY_RUN)]);
    let running = Running::start(chat(), &script, None);
    advance(100).await;
    // The third run starts at 3, fails at 63, and restarts after one second.
    assert_eq!(script.starts(running.origin), [0, 1, 3, 64]);
    running.stop().await;
}

#[tokio::test(start_paused = true)]
async fn cancellation_interrupts_backoff() {
    let script = Script::new(&[Step::FailNow; 7]);
    let running = Running::start(chat(), &script, None);
    // The seventh failure at 63 starts a sixty second delay.
    advance(70).await;
    let before = Instant::now();
    running.stop().await;
    assert_eq!(before.elapsed(), Duration::ZERO);
    assert_eq!(script.starts(before - Duration::from_secs(70)).len(), 7);
}

#[tokio::test(start_paused = true)]
async fn environment_change_during_backoff_restarts_at_once_with_new_values() {
    let script = Script::new(&[Step::FailNow, Step::FailNow, Step::FailNow, Step::FailNow]);
    let built = Arc::new(Mutex::new(Vec::new()));
    let (seen, rebuilt) = (built.clone(), script.clone());
    let build: Build = Arc::new(move |values| {
        seen.lock().unwrap().push(values);
        Ok(Arc::new(Scripted(rebuilt.clone())) as _)
    });
    let running = Running::start(chat(), &script, Some(build));
    // Failures at 0, 1 and 3 leave a four second delay running.
    advance(4).await;
    let values = environment("CHAT_TOKEN", "two");
    running.updates.send_replace(values.clone());
    advance(2).await;
    // Immediate restart at 4, then the reset one second delay after it fails.
    assert_eq!(script.starts(running.origin), [0, 1, 3, 4, 5]);
    // Every restart rebuilds with the latest environment.
    assert_eq!(*built.lock().unwrap(), [None, None, values.clone(), values]);
    running.stop().await;
}

#[tokio::test(start_paused = true)]
async fn webhooky_refusal_waits_for_a_granted_name() {
    let script = Script::new(&[Step::FailNow]);
    let running = Running::start(webhooky(), &script, None);
    advance(3600).await;
    running
        .updates
        .send_replace(environment("UNRELATED", "value"));
    advance(3600).await;
    assert_eq!(script.starts(running.origin), [0]);
    running
        .updates
        .send_replace(environment("GRANTED", "value"));
    advance(1).await;
    assert_eq!(script.starts(running.origin), [0, 7200]);
    running.stop().await;
}

#[tokio::test(start_paused = true)]
async fn transient_rebuild_failure_is_retried() {
    let script = Script::new(&[Step::Hang]);
    let attempts = Arc::new(Mutex::new(Vec::new()));
    let (record, rebuilt) = (attempts.clone(), script.clone());
    let build: Build = Arc::new(move |_| {
        let mut record = record.lock().unwrap();
        record.push(Instant::now());
        if record.len() < 3 {
            Err(std::io::Error::other("transient").into())
        } else {
            Ok(Arc::new(Scripted(rebuilt.clone())) as _)
        }
    });
    let running = Running::start(chat(), &script, Some(build));
    advance(1).await;
    running
        .updates
        .send_replace(environment("CHAT_TOKEN", "two"));
    advance(10).await;
    assert_eq!(attempts.lock().unwrap().len(), 3);
    assert_eq!(script.starts(running.origin), [0, 4]);
    running.stop().await;
}

#[tokio::test(start_paused = true)]
async fn invalid_rebuild_ends_the_source() {
    let script = Script::new(&[Step::Hang]);
    let build: Build = Arc::new(|_| Err(EventError::Invalid("bad configuration".into())));
    let running = Running::start(chat(), &script, Some(build));
    advance(1).await;
    running
        .updates
        .send_replace(environment("CHAT_TOKEN", "two"));
    assert_eq!(
        running.task.await.unwrap(),
        Err("bad configuration".to_owned())
    );
}
