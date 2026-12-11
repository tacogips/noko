use super::{
    host::{WorkerFailure, WorkerRequest},
    plan::Plan,
    protocol::{self, Capability},
    worker::*,
};
use noko_procrun::RunResult;
use serde_json::json;
use std::{
    collections::BTreeMap,
    path::Path,
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

fn fixture() -> (Vec<u8>, Vec<Capability>) {
    let request = WorkerRequest {
        version: 2,
        plan: Plan::parse(json!({"workflowId":"child","outputSchema":{"type":"object"}})).unwrap(),
        environment: BTreeMap::from([("SAFE".into(), "value".into())]),
        credentials: BTreeMap::from([(".config/token".into(), "synthetic".into())]),
    };
    let caps = vec![Capability {
        backend: "synthetic".into(),
        model: "test".into(),
    }];
    let command = protocol::command(
        Path::new("/opt/noko/noko"),
        &request,
        Instant::now() + Duration::from_secs(60),
        &caps,
    )
    .unwrap();
    (command.stdin.unwrap(), caps)
}
async fn serve(
    input: &[u8],
    output: &mut Vec<u8>,
    outcome: PrivateWorkerOutcome,
) -> Result<(), PrivateWorkerError> {
    serve_private_workflow_worker(
        input,
        output,
        CancellationToken::new(),
        async |request, _| {
            assert_eq!(request.plan().workflow_id(), "child");
            assert_eq!(request.capabilities()[0].0, "synthetic");
            assert_eq!(request.credentials().count(), 1);
            outcome
        },
    )
    .await
}
#[tokio::test]
async fn worker_roundtrip_matches_host_reply() {
    let (input, caps) = fixture();
    let mut output = Vec::new();
    serve(
        &input,
        &mut output,
        PrivateWorkerOutcome::Result {
            model: "different-model".into(),
            payload: json!({"ok":true}).as_object().unwrap().clone(),
        },
    )
    .await
    .unwrap();
    let result = RunResult {
        stdout: output,
        ..RunResult::default()
    };
    assert_eq!(
        protocol::reply(&result, "child", &caps)
            .unwrap()
            .root_output,
        json!({"ok":true})
    );
}
#[tokio::test]
async fn worker_rejects_wrong_version() {
    let (input, _) = fixture();
    let mut value: serde_json::Value = serde_json::from_slice(&input).unwrap();
    value["version"] = json!(2);
    let mut input = serde_json::to_vec(&value).unwrap();
    input.push(b'\n');
    assert_eq!(
        serve(
            &input,
            &mut Vec::new(),
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
        )
        .await
        .unwrap_err()
        .exit_code(),
        2
    );
}
#[tokio::test]
async fn worker_rejects_oversize_or_multiline() {
    let (mut input, _) = fixture();
    input.extend_from_slice(b"{}\n");
    assert_eq!(
        serve(
            &input,
            &mut Vec::new(),
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
        )
        .await
        .unwrap_err()
        .exit_code(),
        2
    );
    // Whitespace preserves a valid request while exercising both sides of the limit.
    let (mut boundary, _) = fixture();
    assert_eq!(boundary.pop(), Some(b'\n'));
    boundary.resize(protocol::MAX_RECORD, b' ');
    boundary.push(b'\n');
    let mut output = Vec::new();
    serve(
        &boundary,
        &mut output,
        PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout),
    )
    .await
    .unwrap();
    assert!(!output.is_empty());
    boundary.insert(boundary.len() - 1, b' ');
    let mut output = Vec::new();
    assert_eq!(
        serve(
            &boundary,
            &mut output,
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout),
        )
        .await
        .unwrap_err()
        .exit_code(),
        2
    );
    assert!(output.is_empty());
}
#[tokio::test]
async fn worker_expired_deadline_replies_timeout() {
    let (input, caps) = fixture();
    let mut value: serde_json::Value = serde_json::from_slice(&input).unwrap();
    value["deadline"] = json!(0);
    let mut input = serde_json::to_vec(&value).unwrap();
    input.push(b'\n');
    let mut output = Vec::new();
    serve(
        &input,
        &mut output,
        PrivateWorkerOutcome::Failure(WorkerFailureCode::InvalidOutput),
    )
    .await
    .unwrap();
    assert!(matches!(
        protocol::reply(
            &RunResult {
                stdout: output,
                ..RunResult::default()
            },
            "child",
            &caps
        ),
        Err(WorkerFailure::Timeout)
    ));
}
#[tokio::test]
async fn worker_failure_reply_parses_on_host() {
    let (input, caps) = fixture();
    let mut output = Vec::new();
    serve(
        &input,
        &mut output,
        PrivateWorkerOutcome::Failure(WorkerFailureCode::InvalidOutput),
    )
    .await
    .unwrap();
    assert!(matches!(
        protocol::reply(
            &RunResult {
                stdout: output,
                ..RunResult::default()
            },
            "child",
            &caps
        ),
        Err(WorkerFailure::InvalidOutput)
    ));
}

#[tokio::test]
async fn worker_rejects_unknown_invalid_and_duplicate_fields() {
    let (input, _) = fixture();
    let text = std::str::from_utf8(&input).unwrap();
    let unknown = text.replacen('{', "{\"unexpected\":true,", 1);
    let duplicate = text.replacen('{', "{\"version\":3,", 1);
    let mut invalid: serde_json::Value = serde_json::from_slice(&input).unwrap();
    invalid["version"] = json!("three");
    let invalid = format!("{}\n", invalid);
    for record in [unknown, duplicate, invalid] {
        let mut output = Vec::new();
        let error = serve(
            record.as_bytes(),
            &mut output,
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout),
        )
        .await
        .unwrap_err();
        assert_eq!(error.exit_code(), 2);
        assert!(output.is_empty());
    }
}

#[tokio::test]
async fn worker_cancellation_before_read_produces_no_output() {
    let cancel = CancellationToken::new();
    cancel.cancel();
    let mut output = Vec::new();
    let error = serve_private_workflow_worker(&b""[..], &mut output, cancel, async |_, _| {
        PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
    })
    .await
    .unwrap_err();
    assert_eq!(error.exit_code(), 130);
    assert!(output.is_empty());
}

#[tokio::test]
async fn worker_cancellation_during_read_produces_no_output() {
    let (_writer, reader) = tokio::io::duplex(64);
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let mut output = Vec::new();
    let task = async move {
        tokio::task::yield_now().await;
        trigger.cancel();
    };
    let (result, ()) = tokio::join!(
        serve_private_workflow_worker(reader, &mut output, cancel, async |_, _| {
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
        },),
        task
    );
    assert_eq!(result.unwrap_err().exit_code(), 130);
    assert!(output.is_empty());
}

#[tokio::test]
async fn worker_cancellation_during_execution_produces_no_output() {
    let (input, _) = fixture();
    let cancel = CancellationToken::new();
    let trigger = cancel.clone();
    let mut output = Vec::new();
    let result =
        serve_private_workflow_worker(input.as_slice(), &mut output, cancel, async move |_, _| {
            trigger.cancel();
            std::future::pending::<PrivateWorkerOutcome>().await
        })
        .await;
    assert_eq!(result.unwrap_err().exit_code(), 130);
    assert!(output.is_empty());
}

#[tokio::test]
async fn worker_rejects_host_invalid_plan_before_execution() {
    let (input, _) = fixture();
    let mut value: serde_json::Value = serde_json::from_slice(&input).unwrap();
    value["plan"]["maxSteps"] = json!(0);
    assert!(Plan::parse(value["plan"].clone()).is_err());
    let input = format!("{value}\n");
    let mut output = Vec::new();
    let error = serve_private_workflow_worker(
        input.as_bytes(),
        &mut output,
        CancellationToken::new(),
        async |_, _| panic!("invalid plan reached executor"),
    )
    .await
    .unwrap_err();
    assert_eq!(error.exit_code(), 2);
    assert!(output.is_empty());
}

#[tokio::test]
async fn duplicate_map_keys_use_last_value() {
    // serde_json maps and BTreeMap use last-wins for duplicate entries.
    let (input, _) = fixture();
    let text = std::str::from_utf8(&input)
        .unwrap()
        .replace("\"variables\":{}", "\"variables\":{\"key\":1,\"key\":2}")
        .replace("\"SAFE\":\"value\"", "\"SAFE\":\"first\",\"SAFE\":\"last\"");
    let mut output = Vec::new();
    serve_private_workflow_worker(
        text.as_bytes(),
        &mut output,
        CancellationToken::new(),
        async |request, _| {
            assert_eq!(request.plan().variables()["key"], json!(2));
            assert_eq!(request.environment()["SAFE"], "last");
            PrivateWorkerOutcome::Failure(WorkerFailureCode::Timeout)
        },
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn worker_rejects_invalid_environment_and_credentials() {
    let (input, _) = fixture();
    let original: serde_json::Value = serde_json::from_slice(&input).unwrap();
    for (field, value) in [
        ("environment", json!({"HOME":"/tmp"})),
        (
            "credentials",
            json!([{ "homePath":"../escape", "value":"synthetic" }]),
        ),
        (
            "credentials",
            json!([{ "homePath":"token", "value":"one" }, { "homePath":"token", "value":"two" }]),
        ),
    ] {
        let mut request = original.clone();
        request[field] = value;
        let input = format!("{request}\n");
        let mut output = Vec::new();
        let error = serve_private_workflow_worker(
            input.as_bytes(),
            &mut output,
            CancellationToken::new(),
            async |_, _| panic!("invalid request reached executor"),
        )
        .await
        .unwrap_err();
        assert_eq!(error.exit_code(), 2);
        assert!(output.is_empty());
    }
}
