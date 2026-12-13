use noko_ai_agents::{
    cli::{self, CliIo},
    core::EnvMap,
};
use serde_json::{Value, json};
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

fn input() -> Value {
    json!({"model":"jev-test", "state":{"image":"fixture"}, "questions":{
        "choice":{"type":"choice","instructions":"choose","criteria":{"a":"A","b":"B"}},
        "score":{"type":"score","instructions":"rate","criteria":["low","high"]},
        "noul":{"type":"noul","instructions":"yes?"},
        "box":{"type":"box","instructions":"find fixture"}},
        "assets":{"fixture":{"format":"png","data_base64":"AQID"}}})
}
fn response() -> Value {
    json!({"model":"jev-result","answers":{
        "choice":{"type":"choice","choice":"a","confidence":0.6,"probabilities":{"a":0.7,"b":0.3}},
        "score":{"type":"score","score":0.4,"confidence":0.2,"legend":{"0":"low","1":"high"},"probabilities":{"0":0.6,"1":0.4}},
        "noul":{"type":"noul","noul":0.8},
        "box":{"type":"box","box":{"top":0.1,"bottom":0.8,"left":0.2,"right":0.9},"confidence":0.9}},
        "usage":{"input_tokens":10,"output_tokens":5}})
}
async fn run(args: Vec<String>, input: Value, env: EnvMap) -> (i32, String, String) {
    run_raw(args, input.to_string(), env, CancellationToken::new()).await
}
async fn run_raw(
    args: Vec<String>,
    input: String,
    env: EnvMap,
    cancel: CancellationToken,
) -> (i32, String, String) {
    let (mut out, stdout) = tokio::io::duplex(65536);
    let (mut err, stderr) = tokio::io::duplex(65536);
    let io = CliIo {
        stdin: Box::new(std::io::Cursor::new(input.into_bytes())),
        stdout: Box::new(stdout),
        stderr: Box::new(stderr),
    };
    let code = cli::run(args, env, io, cancel).await;
    let mut output = String::new();
    let mut errors = String::new();
    out.read_to_string(&mut output).await.unwrap();
    err.read_to_string(&mut errors).await.unwrap();
    (code, output, errors)
}

#[tokio::test]
async fn rejects_duplicate_named_questions_before_dispatch() {
    let server = MockServer::start().await;
    let payload = r#"{"model":"jev-test","state":{},"questions":{"same":{"type":"noul","instructions":"first"},"same":{"type":"noul","instructions":"second"}}}"#;
    for _ in 0..2 {
        let (code, output, err) = run_raw(
            args(&server),
            payload.into(),
            env(),
            CancellationToken::new(),
        )
        .await;
        assert_eq!(code, 2);
        assert!(output.is_empty());
        assert_eq!(err, "UsageError: invalid typed request\n");
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn rejects_duplicate_assets_and_choice_criteria_before_dispatch() {
    let server = MockServer::start().await;
    let payloads = [
        r#"{"model":"jev-test","state":"fixture","questions":{"q":{"type":"noul","instructions":"yes"}},"assets":{"image":{"format":"png","data_base64":"AQID"},"image":{"format":"png","data_base64":"AQID"}}}"#,
        r#"{"model":"jev-test","state":"fixture","questions":{"q":{"type":"choice","instructions":"choose","criteria":{"a":"A","a":"A","b":"B"}}}}"#,
    ];
    for payload in payloads {
        let (code, output, err) = run_raw(
            args(&server),
            payload.into(),
            env(),
            CancellationToken::new(),
        )
        .await;
        assert_eq!(code, 2);
        assert!(output.is_empty());
        assert_eq!(err, "UsageError: invalid typed request\n");
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn cancellation_stops_in_flight_decide_without_retry() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/systemone"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_secs(10)))
        .mount(&server)
        .await;
    let cancel = CancellationToken::new();
    let run = run_raw(args(&server), input().to_string(), env(), cancel.clone());
    tokio::pin!(run);
    let request_started = async {
        loop {
            if !server.received_requests().await.unwrap().is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::select! {
        result = &mut run => panic!("decide exited before cancellation: {result:?}"),
        result = tokio::time::timeout(Duration::from_secs(3), request_started) => {
            result.expect("request did not start");
        }
    }
    cancel.cancel();
    let (code, output, err) = tokio::time::timeout(Duration::from_secs(2), &mut run)
        .await
        .expect("cancelled decide did not exit promptly");
    assert_eq!(code, 1);
    assert!(output.is_empty());
    assert!(err.to_lowercase().contains("cancel"), "{err}");
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
fn args(server: &MockServer) -> Vec<String> {
    [
        "decide",
        "--provider",
        "typesafe",
        "--request-stdin",
        "true",
        "--test-loopback",
        "true",
        "--base-url",
        &format!("{}/v1", server.uri()),
    ]
    .iter()
    .map(|s| (*s).into())
    .collect()
}
fn env() -> EnvMap {
    [("TYPESAFE_API_KEY".into(), "synthetic-secret".into())]
        .into_iter()
        .collect()
}
#[tokio::test]
async fn dispatches_all_typed_questions_over_real_loopback() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/systemone"))
        .and(header("authorization", "Bearer synthetic-secret"))
        .and(header("typesafe-danger-zone-images", "true"))
        .respond_with(ResponseTemplate::new(200).set_body_json(response()))
        .expect(1)
        .mount(&server)
        .await;
    let (code, output, err) = run(args(&server), input(), env()).await;
    assert_eq!(code, 0, "{err}");
    assert_eq!(serde_json::from_str::<Value>(&output).unwrap(), response());
    let requests = server.received_requests().await.unwrap();
    let body: Value = serde_json::from_slice(&requests[0].body).unwrap();
    assert_eq!(body["questions"], input()["questions"]);
    assert_eq!(body["assets"]["fixture"]["data_base64"], "AQID");
}
#[tokio::test]
async fn rejects_invalid_input_and_redacts_provider_errors() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(401).set_body_string("synthetic-secret"))
        .expect(1)
        .mount(&server)
        .await;
    let (code, _, err) = run(args(&server), input(), env()).await;
    assert_eq!(code, 1);
    assert!(err.contains("401"));
    assert!(!err.contains("synthetic-secret"));
    let mut bad = input();
    bad["api_key"] = json!("synthetic-secret");
    let (code, _, err) = run(args(&server), bad, env()).await;
    assert_eq!(code, 2);
    assert!(!err.contains("synthetic-secret"));
    let mut no_flag = args(&server);
    no_flag.drain(5..7);
    let (code, _, _) = run(no_flag, input(), env()).await;
    assert_eq!(code, 2);
    let (code, _, err) = run(args(&server), input(), EnvMap::new()).await;
    assert_eq!(code, 1);
    assert!(err.contains("credential"));
}
