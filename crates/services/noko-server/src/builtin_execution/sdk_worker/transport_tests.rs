use super::super::{SdkWorkerKind, config::WorkerConfig, transport::execute};
use bytes::Bytes;
use noko_ai_agents::{
    driver::httpturn::{
        BufferedHttpResponse, HttpBodyStream, HttpRequest, StreamingHttpResponse,
        StreamingHttpTransport, TransportFailure,
    },
    executor::BoxFuture,
};
use noko_clock::SystemClock;
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Fake {
    requests: Mutex<Vec<HttpRequest>>,
    response: &'static str,
    block: bool,
    started: tokio::sync::Notify,
    observed_cancel: AtomicBool,
}
struct CancelObserver<'a> {
    token: &'a CancellationToken,
    observed: &'a AtomicBool,
}
impl Drop for CancelObserver<'_> {
    fn drop(&mut self) {
        self.observed
            .store(self.token.is_cancelled(), Ordering::SeqCst);
    }
}
impl StreamingHttpTransport for Fake {
    fn send_buffered<'a>(
        &'a self,
        _: HttpRequest,
        _: u64,
        _: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async { panic!("unexpected buffered request") })
    }
    fn send_streaming<'a>(
        &'a self,
        request: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            self.requests.lock().unwrap().push(request);
            if self.block {
                let _observer = CancelObserver {
                    token: cancel,
                    observed: &self.observed_cancel,
                };
                self.started.notify_one();
                cancel.cancelled().await;
                return Err(TransportFailure::Cancelled);
            }
            let (tx, rx) = tokio::sync::mpsc::channel(1);
            tx.send(Ok(Bytes::from_static(self.response.as_bytes())))
                .await
                .unwrap();
            drop(tx);
            Ok(StreamingHttpResponse {
                status: 200,
                headers: Default::default(),
                body: HttpBodyStream::Chunks(rx),
            })
        })
    }
}
fn fake(response: &'static str, block: bool) -> Arc<Fake> {
    Arc::new(Fake {
        requests: Mutex::new(vec![]),
        response,
        block,
        started: tokio::sync::Notify::new(),
        observed_cancel: AtomicBool::new(false),
    })
}
fn config() -> WorkerConfig {
    WorkerConfig {
        model: "allowed".into(),
        prompt: "hello".into(),
        system_prompt: None,
        max_tokens: Some(5),
    }
}
#[tokio::test]
async fn sdk_worker_maps_three_single_vendor_requests() {
    for (kind, data, path, field) in [
        (
            SdkWorkerKind::Codex,
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
            "/responses",
            "max_output_tokens",
        ),
        (
            SdkWorkerKind::Claude,
            "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
            "/messages",
            "max_tokens",
        ),
        (
            SdkWorkerKind::Gemini,
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]},\"finishReason\":\"STOP\"}]}\n\n",
            ":streamGenerateContent",
            "maxOutputTokens",
        ),
    ] {
        let mut grant = super::grant();
        grant.kind = kind;
        let auth = grant.authorize(&grant.workflow_id, kind, false).unwrap();
        let fake = fake(data, false);
        let result = execute(
            &auth,
            config(),
            fake.clone(),
            Arc::new(SystemClock),
            CancellationToken::new(),
            Duration::from_secs(2),
        )
        .await
        .unwrap();
        assert_eq!(result["text"], "hi");
        let requests = fake.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert!(requests[0].url.contains(path));
        let body: serde_json::Value = serde_json::from_slice(&requests[0].body).unwrap();
        assert!(body.to_string().contains(field));
        assert!(!body.to_string().contains("tools"));
    }
}
#[tokio::test]
async fn sdk_worker_rejects_missing_terminal_and_cancels() {
    let grant = super::grant();
    let auth = grant
        .authorize(&grant.workflow_id, grant.kind, false)
        .unwrap();
    let bad = fake(
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}\n\n",
        false,
    );
    assert!(
        execute(
            &auth,
            config(),
            bad,
            Arc::new(SystemClock),
            CancellationToken::new(),
            Duration::from_secs(2)
        )
        .await
        .is_err()
    );
    let blocked = fake("", true);
    assert!(
        execute(
            &auth,
            config(),
            blocked,
            Arc::new(SystemClock),
            CancellationToken::new(),
            Duration::from_millis(10)
        )
        .await
        .is_err()
    );
    let cancel = CancellationToken::new();
    cancel.cancel();
    let unused = fake("", true);
    assert!(
        execute(
            &auth,
            config(),
            unused.clone(),
            Arc::new(SystemClock),
            cancel,
            Duration::from_secs(2)
        )
        .await
        .is_err()
    );
    assert!(unused.requests.lock().unwrap().is_empty());
}

#[tokio::test]
async fn sdk_worker_cancels_in_flight_transport() {
    let grant = super::grant();
    let auth = grant
        .authorize(&grant.workflow_id, grant.kind, false)
        .unwrap();
    let blocked = fake("", true);
    let cancel = CancellationToken::new();
    let work = execute(
        &auth,
        config(),
        blocked.clone(),
        Arc::new(SystemClock),
        cancel.clone(),
        Duration::from_secs(2),
    );
    let stop = async {
        blocked.started.notified().await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(work, stop);
    assert!(result.is_err());
    assert!(blocked.observed_cancel.load(Ordering::SeqCst));
    assert_eq!(blocked.requests.lock().unwrap().len(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn cursor_worker_uses_only_granted_fake_acp_launcher() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let launcher = dir.path().canonicalize().unwrap().join("fake-agent");
    std::fs::write(&launcher, r##"#!/usr/bin/python3
import json, sys
assert sys.argv[1:] == ['acp']
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get('method')
    if method == 'initialize': result = {'protocolVersion': 1}
    elif method == 'session/new': result = {'sessionId': 'test', 'models': {'currentModelId':'default', 'availableModels':[]}}
    elif method == 'session/set_model':
        assert msg['params']['modelId'] == 'allowed'
        open('model', 'w').write(msg['params']['modelId'])
        result = {}
    elif method == 'session/prompt':
        print(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'sessionId':'test','update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':'hello'}}}}), flush=True)
        result = {'stopReason':'end_turn'}
    else: continue
    print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':result}), flush=True)
"##).unwrap();
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut grant = super::grant();
    grant.kind = SdkWorkerKind::Cursor;
    assert!(
        grant
            .authorize(&grant.workflow_id, grant.kind, false)
            .is_none()
    );
    grant = super::super::SdkWorkerGrant::cursor_acp(
        grant.workflow_id.clone(),
        launcher,
        dir.path().to_path_buf(),
        Duration::from_secs(15),
        100,
        1024,
    );
    grant.models.insert("allowed".into());
    grant.default_model = "allowed".into();
    let auth = grant
        .authorize(&grant.workflow_id, grant.kind, false)
        .unwrap();
    let transport = fake("", false);
    let mut worker_config = config();
    worker_config.max_tokens = None;
    worker_config.model = "allowed".into();
    let output = execute(
        &auth,
        worker_config,
        transport.clone(),
        Arc::new(SystemClock),
        CancellationToken::new(),
        Duration::from_secs(15),
    )
    .await
    .unwrap();
    assert_eq!(
        std::fs::read_to_string(dir.path().join("model")).unwrap(),
        "allowed"
    );
    assert_eq!(output["text"], "hello");
    assert_eq!(output["executionBackend"], "cursorAcpAgent");
    assert!(transport.requests.lock().unwrap().is_empty());
}
