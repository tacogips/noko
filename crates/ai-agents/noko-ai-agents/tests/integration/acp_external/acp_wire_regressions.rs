use super::*;
use std::{path::PathBuf, time::Duration};

// The blocked sink lets the wire reader process an entire adversarial burst
// before prompt() resumes, without relying on scheduler timing.
struct MarkerSink {
    marker: PathBuf,
    events: Mutex<Vec<AgentEvent>>,
}
impl EventSink for MarkerSink {
    fn emit(&self, event: AgentEvent) -> BoxFuture<'_, Result<(), AgentError>> {
        Box::pin(async move {
            self.events.lock().unwrap().push(event);
            tokio::time::timeout(Duration::from_secs(5), async {
                while !self.marker.exists() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            })
            .await
            .expect("launcher must finish its burst");
            Ok(())
        })
    }
}

fn input() -> TurnInput {
    TurnInput {
        prompt: "hello".into(),
        images: vec![],
        output_schema: None,
        model_override: None,
        effort_override: None,
    }
}

fn launcher(dir: &std::path::Path, scenario: &str) -> PathBuf {
    let path = dir.join("fake-agent");
    let script = format!(
        r##"#!/usr/bin/python3
import fcntl, json, os, signal, subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', '''
import fcntl, signal, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
lock = open('descendant.lock', 'w')
fcntl.flock(lock, fcntl.LOCK_EX)
open('descendant-ready', 'w').close()
time.sleep(300)
'''], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
lock = open('parent.lock', 'w')
fcntl.flock(lock, fcntl.LOCK_EX)
deadline = time.monotonic() + 20
while not os.path.exists('descendant-ready'):
    if time.monotonic() > deadline: raise RuntimeError('descendant did not start')
    time.sleep(0.01)
open('pids', 'w').write(str(os.getpid()) + ' ' + str(child.pid))
signal.signal(signal.SIGTERM, lambda *_: None)
def send(msg): print(json.dumps(msg), flush=True)
def update(session, text):
    send({{'jsonrpc':'2.0','method':'session/update','params':{{'sessionId':session,'update':{{'sessionUpdate':'agent_message_chunk','content':{{'type':'text','text':text}}}}}}}})
def reply(id, result): send({{'jsonrpc':'2.0','id':id,'result':result}})
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize':
        if {scenario:?} == 'unknown':
            reply(999999, {{'protocolVersion':1}})
            open('burst', 'w').close()
            continue
        reply(msg['id'], {{'protocolVersion':1}})
    elif method == 'session/new': reply(msg['id'], {{'sessionId':'test'}})
    elif method == 'session/prompt':
        if {scenario:?} == 'mismatch': update('wrong', 'bad')
        elif {scenario:?} == 'overflow':
            update('test', 'first')
            for i in range(500): update('test', 'extra')
        elif {scenario:?} == 'duplicate':
            update('test', 'first')
            reply(msg['id'], {{'stopReason':'end_turn'}})
            reply(msg['id'], {{'stopReason':'end_turn'}})
        elif {scenario:?} == 'late':
            update('test', 'first')
            reply(msg['id'], {{'stopReason':'end_turn'}})
            update('test', 'late')
        if {scenario:?} != 'mismatch':
            # The permission response proves the reader processed all prior frames.
            send({{'jsonrpc':'2.0','id':88,'method':'session/request_permission','params':{{'sessionId':'test','toolCall':{{}},'options':[]}}}})
            permission = json.loads(sys.stdin.readline())
            assert permission['id'] == 88
        open('burst', 'w').close()
while True: time.sleep(1)
"##
    );
    std::fs::write(&path, script).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    path
}

// A liveness guard against hangs, not a behavioural assertion. Initialization
// starts two interpreter processes and can wait out the termination grace of a
// descendant that ignores SIGTERM; a prompt can also spend that grace in close.
// The bound must stay far above that under full-suite load.
const LIVENESS_BOUND: Duration = Duration::from_secs(30);

async fn scenario(name: &str) {
    let dir = tempfile::tempdir().unwrap();
    let path = launcher(dir.path(), name);
    let executor = ConfinedAcpExecutor::new(
        AcpBackend::Cursor,
        path,
        dir.path().into(),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let opened = tokio::time::timeout(
        LIVENESS_BOUND,
        executor.open_session(config(Vendor::CursorAcp), Arc::new(Client)),
    )
    .await
    .expect("initialization must finish");
    let parent = std::fs::read_to_string(dir.path().join("pids"))
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .parse::<i32>()
        .unwrap();
    let mut fixture = CustodyFixture {
        dir,
        parent: rustix::process::Pid::from_raw(parent).unwrap(),
        armed: true,
    };
    if name == "unknown" {
        assert!(
            matches!(opened, Err(AgentError::Process(ref message)) if message == "ACP protocol error during initialization")
        );
    } else {
        let mut session = opened.unwrap();
        let sink = MarkerSink {
            marker: fixture.dir.path().join("burst"),
            events: Mutex::new(vec![]),
        };
        let result = tokio::time::timeout(
            LIVENESS_BOUND,
            session.prompt(CancellationToken::new(), input(), &sink),
        )
        .await
        .expect("prompt must finish");
        match name {
            "late" => {
                assert_eq!(result.unwrap().result_text, "first");
                assert_eq!(
                    *sink.events.lock().unwrap(),
                    vec![AgentEvent::TextDelta("first".into())]
                );
                session.close().await.unwrap();
            }
            "mismatch" => assert!(
                matches!(result, Err(AgentError::Process(ref message)) if message == "ACP session mismatch")
            ),
            "overflow" | "duplicate" => assert!(matches!(result, Err(AgentError::Process(_)))),
            _ => unreachable!(),
        }
        drop(session);
    }
    assert_stopped(&mut fixture).await;
}

#[tokio::test]
async fn unknown_initialization_response_is_protocol_error() {
    scenario("unknown").await;
}
#[tokio::test]
async fn overflowing_updates_fail_closed() {
    scenario("overflow").await;
}
#[tokio::test]
async fn mismatched_session_update_fails_closed() {
    scenario("mismatch").await;
}
#[tokio::test]
async fn duplicate_prompt_response_fails_closed() {
    scenario("duplicate").await;
}
#[tokio::test]
async fn post_reply_update_is_dropped() {
    scenario("late").await;
}
