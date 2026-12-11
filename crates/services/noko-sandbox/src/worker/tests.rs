use super::*;

use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    time::{Duration, UNIX_EPOCH},
};

use serde_json::json;

use crate::EnvMap;

const REQUEST: &[u8] = br#"{"version":4,"capabilities":["validation-rejection"],"input":{"node":{"id":"fixture","model":"fixture-model","executionBackend":"officialOpenAISDK"},"promptText":"invented","arguments":{},"mergedVariables":{},"agentEnvironment":{},"executionIndex":1},"supervisorMode":false}"#;
const EVENT: &[u8] = br#"{"version":2,"kind":"event","event":{"provider":"fixture","eventType":"progress","isDelta":false}}"#;
const RESULT: &[u8] = br#"{"version":2,"kind":"result","output":{"provider":"fixture","model":"fixture-model","promptText":"","completionPassed":true,"when":{"always":true},"payload":{"fixture":true}},"vendorSessionId":"synthetic"}"#;

fn request() -> WorkerRequest {
    read_worker_request(REQUEST).unwrap()
}

fn private_request() -> WorkerRequest {
    let mut request = request();
    request.ephemeral_home = Some(true);
    request.capabilities.push(WorkerCapability::EphemeralHome);
    request.input.node.output = Some(WorkerOutputContract {
        native_structured_output: None,
        json_schema: Some(
            json!({"type":"object","properties":{"fixture":{"type":"boolean"}},"required":["fixture"]}),
        ),
        fields: Map::new(),
    });
    request
}

fn capture(stdout: Vec<u8>) -> RunResult {
    RunResult {
        stdout,
        ..RunResult::default()
    }
}

#[test]
fn worker_capture_is_bounded_and_rejects_truncated_output() {
    let mut command = CommandSpec::new("/fixture/noko");
    command.output_limit = Some(MAX_CAPTURE_BYTES + 1);
    let command = prepare_worker_command(command, WorkerCommandName::Noko, &request()).unwrap();
    assert_eq!(command.output_limit, Some(MAX_CAPTURE_BYTES));

    let mut result = framed(&[RESULT]);
    result.truncated = true;
    assert!(matches!(
        collect_worker_output(&result, false),
        Err(WorkerError::InvalidRecord)
    ));
    result.truncated = false;
    result.stderr = vec![0; MAX_CAPTURE_BYTES as usize + 1];
    assert!(matches!(
        collect_worker_output(&result, false),
        Err(WorkerError::InvalidRecord)
    ));
}

#[test]
fn cancellation_failure_code_round_trips_on_the_wire() {
    let value = serde_json::to_string(&WorkerFailureCode::Cancelled).unwrap();
    assert_eq!(value, "\"cancelled\"");
    assert_eq!(
        serde_json::from_str::<WorkerFailureCode>(&value).unwrap(),
        WorkerFailureCode::Cancelled
    );
}

#[test]
fn worker_nonzero_process_exit_rejects_even_valid_terminal_output() {
    let mut result = framed(&[RESULT]);
    result.exit_code = 42;
    assert!(matches!(
        collect_worker_output(&result, false),
        Err(WorkerError::ProcessExit(42))
    ));
}

fn framed(records: &[&[u8]]) -> RunResult {
    let mut bytes = Vec::new();
    for record in records {
        bytes.extend_from_slice(record);
        bytes.push(b'\n');
    }
    capture(bytes)
}

#[test]
fn swift_v4_keys_capabilities_date_and_exact_hidden_alias_round_trip() {
    let mut request = request();
    assert_eq!(
        request.input.node.backend_fields["executionBackend"],
        "officialOpenAISDK"
    );
    request.deadline = Some(42.5);
    assert_eq!(
        request.deadline_time().unwrap().unwrap(),
        UNIX_EPOCH + Duration::from_millis(978_307_242_500)
    );
    let input = encode_worker_request(&request).unwrap();
    let command = prepare_worker_command(
        CommandSpec::new("/fixture/noko"),
        WorkerCommandName::Noko,
        &request,
    )
    .unwrap();
    assert_eq!(command.args, ["__noko-node-worker"]);
    assert_eq!(command.stdin.as_deref(), Some(input.as_slice()));
    assert!(!command.inherit_env);
    assert!(command.deadline.is_some());
    assert_eq!(
        WorkerCommandName::try_from("__noko-node-worker"),
        Ok(WorkerCommandName::Noko)
    );
    for rejected in ["__riela-node-worker", "node-worker"] {
        assert!(
            matches!(
                WorkerCommandName::try_from(rejected),
                Err(WorkerError::InvalidRequest)
            ),
            "{rejected}"
        );
    }
    request.version = 3;
    assert!(matches!(
        encode_worker_request(&request),
        Err(WorkerError::UnsupportedRequestVersion)
    ));
    request.version = 4;
    request
        .capabilities
        .push(WorkerCapability::ValidationRejection);
    assert!(matches!(
        encode_worker_request(&request),
        Err(WorkerError::InvalidRequest)
    ));
    request.capabilities.pop();
    request.input.node.sandbox = Some(json!({"backend":"container"}));
    assert!(matches!(
        encode_worker_request(&request),
        Err(WorkerError::InvalidRequest)
    ));
    request.input.node.sandbox = None;
    request.deadline = Some(1.0e18);
    assert!(matches!(
        encode_worker_request(&request),
        Err(WorkerError::InvalidRequest)
    ));
}

#[test]
fn request_framing_rejects_second_line_and_overflow() {
    let mut joined = REQUEST.to_vec();
    joined.push(b'\n');
    joined.extend_from_slice(REQUEST);
    assert!(matches!(
        read_worker_request(joined.as_slice()),
        Err(WorkerError::InvalidRequest)
    ));
    assert!(matches!(
        read_worker_request(b"\xff".as_slice()),
        Err(WorkerError::InvalidRequest)
    ));
    let mut bytes = REQUEST.to_vec();
    bytes.resize(MAX_WORKER_RECORD_BYTES, b' ');
    bytes.push(b'\n');
    assert!(read_worker_request(bytes.as_slice()).is_ok());
    bytes[MAX_WORKER_RECORD_BYTES] = b' ';
    bytes.push(b'\n');
    assert!(matches!(
        read_worker_request(bytes.as_slice()),
        Err(WorkerError::RecordTooLarge)
    ));
}

#[test]
fn v2_events_precede_exactly_one_terminal_and_child_refusal_beats_stdout() {
    let capture = framed(&[EVENT, RESULT]);
    let reply = collect_worker_output(&capture, false).unwrap();
    assert_eq!(reply.events[0].event_type, "progress");
    assert!(
        matches!(reply.terminal, WorkerRecord::Result { vendor_session_id: Some(session), .. } if session == "synthetic")
    );
    assert!(matches!(
        collect_worker_output(&framed(&[EVENT]), false),
        Err(WorkerError::MissingTerminal)
    ));
    for entries in [&[RESULT, RESULT][..], &[RESULT, EVENT], &[EVENT, b""][..]] {
        assert!(matches!(
            collect_worker_output(&framed(entries), false),
            Err(WorkerError::InvalidRecord)
        ));
    }
    let mixed = br#"{"version":2,"kind":"result","event":{"provider":"fixture","eventType":"progress","isDelta":false},"output":{"provider":"fixture","model":"fixture","promptText":"","completionPassed":true,"payload":{}}}"#;
    assert!(matches!(
        collect_worker_output(&framed(&[mixed]), false),
        Err(WorkerError::InvalidRecord)
    ));
    assert!(matches!(
        collect_worker_output(
            &framed(&[br#"{"version":1,"kind":"rejected","rejection":"fixture"}"#]),
            false
        ),
        Err(WorkerError::UnsupportedRecordVersion)
    ));
    assert!(matches!(
        collect_worker_output(&capture, true),
        Err(WorkerError::InvalidRecord)
    ));
    let RunResult { stdout, .. } = capture;
    assert!(matches!(
        collect_worker_output(
            &RunResult {
                exit_code: 112,
                stdout,
                ..RunResult::default()
            },
            false
        ),
        Err(WorkerError::GuestRefused)
    ));
}

struct GuestFixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    env: EnvMap,
}

impl GuestFixture {
    fn new() -> Self {
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let path = temp.path().canonicalize().unwrap();
        let home = path.join("home");
        fs::create_dir(&home).unwrap();
        for directory in [&path, &home] {
            fs::set_permissions(directory, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let env = EnvMap::from([("HOME".to_owned(), home.to_str().unwrap().to_owned())]);
        Self {
            _temp: temp,
            home,
            env,
        }
    }
    fn verify(&self) -> WorkerGuestHome {
        WorkerGuestHome::verify(&self.home, &self.env).unwrap()
    }
}

struct RejectReads;
impl Read for RejectReads {
    fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
        panic!("must refuse before reading stdin")
    }
}

#[tokio::test]
async fn verified_home_refuses_tampering_before_reading_or_dispatch() {
    let fixture = GuestFixture::new();
    assert!(matches!(
        WorkerGuestHome::verify(Path::new("/fixture/home"), &fixture.env),
        Err(WorkerError::GuestRefused)
    ));
    let home = fixture.verify();
    fs::rename(&fixture.home, fixture.home.with_extension("original")).unwrap();
    symlink(fixture.home.with_extension("original"), &fixture.home).unwrap();
    let mut output = Vec::new();
    let result = serve_node_worker(
        &home,
        RejectReads,
        &mut output,
        CancellationToken::new(),
        async |_, _| panic!("must refuse before dispatch"),
        |_, _| false,
    )
    .await;
    assert_eq!(result.unwrap_err().exit_code(), WORKER_GUEST_REFUSAL_EXIT);
    assert!(output.is_empty());
}

#[tokio::test]
async fn argv_stdin_to_guest_private_credential_and_sanitized_result_round_trip() {
    let fixture = GuestFixture::new();
    let home = fixture.verify();
    let mut request = private_request();
    request.credentials = Some(vec![WorkerCredential {
        home_path: ".fixture/credential".into(),
        value: "invented credential bytes".into(),
    }]);
    let command = prepare_worker_command(
        CommandSpec::new("/fixture/noko"),
        WorkerCommandName::Noko,
        &request,
    )
    .unwrap();
    let mut output = Vec::new();
    let wire = command.stdin.as_deref().unwrap();
    let expected = fixture.home.join(".fixture/credential");
    serve_node_worker(
        &home,
        wire,
        &mut output,
        CancellationToken::new(),
        async |request, _| {
            assert!(request.credentials.is_none());
            assert_eq!(fs::read(&expected).unwrap(), b"invented credential bytes");
            assert_eq!(
                fs::metadata(&expected).unwrap().permissions().mode() & 0o777,
                0o600
            );
            let mut response = collect_worker_output(&framed(&[EVENT, RESULT]), false).unwrap();
            match &mut response.terminal {
                WorkerRecord::Result { output, .. } => {
                    output.provider = "invented credential bytes".into();
                    output.prompt_text = "invented credential bytes".into();
                }
                _ => unreachable!(),
            }
            response
        },
        |schema, payload| schema["type"] == "object" && payload["fixture"] == true,
    )
    .await
    .unwrap();
    assert!(!String::from_utf8_lossy(&output).contains("invented"));
    assert!(!String::from_utf8_lossy(&output).contains("synthetic"));
    let response = collect_worker_output(&capture(output), true).unwrap();
    assert!(response.events.is_empty());
    assert!(
        matches!(response.terminal, WorkerRecord::Result { output, vendor_session_id: None } if output.provider == "unreported" && output.payload["fixture"] == true)
    );
}

#[tokio::test]
async fn deadlines_and_disallowed_private_credentials_do_not_dispatch() {
    let fixture = GuestFixture::new();
    let home = fixture.verify();
    let mut request = private_request();
    request.deadline = Some(0.0);
    let mut output = Vec::new();
    serve_node_worker(
        &home,
        encode_worker_request(&request).unwrap().as_slice(),
        &mut output,
        CancellationToken::new(),
        async |_, _| panic!("expired execution dispatched"),
        |_, _| false,
    )
    .await
    .unwrap();
    assert!(
        matches!(collect_worker_output(&capture(output), true).unwrap().terminal, WorkerRecord::Failure { failure, .. } if failure.code == WorkerFailureCode::Timeout)
    );

    request.deadline = None;
    request.credentials = Some(vec![
        WorkerCredential {
            home_path: "valid".into(),
            value: "fixture".into(),
        },
        WorkerCredential {
            home_path: "../outside".into(),
            value: "fixture".into(),
        },
    ]);
    let mut output = Vec::new();
    let error = serve_node_worker(
        &home,
        encode_worker_request(&request).unwrap().as_slice(),
        &mut output,
        CancellationToken::new(),
        async |_, _| panic!("invalid credentials dispatched"),
        |_, _| false,
    )
    .await
    .unwrap_err();
    assert_eq!(error.exit_code(), 112);
    assert!(output.is_empty());
    assert!(!fixture.home.join("valid").exists());
    assert!(fixture.home.read_dir().unwrap().next().is_none());
}

#[test]
fn response_record_has_the_same_exact_byte_boundary() {
    let mut frame = RESULT.to_vec();
    frame.resize(MAX_WORKER_RECORD_BYTES, b' ');
    assert!(decode_record(&frame, false).is_ok());
    frame.push(b' ');
    assert!(matches!(
        decode_record(&frame, false),
        Err(WorkerError::RecordTooLarge)
    ));
}

#[tokio::test]
async fn cancellation_reaches_the_adapter_and_waits_for_its_teardown() {
    use std::sync::atomic::{AtomicBool, Ordering};

    let fixture = GuestFixture::new();
    let home = fixture.verify();
    let cancel = CancellationToken::new();
    let started = tokio::sync::Notify::new();
    let stopped = AtomicBool::new(false);
    let mut output = Vec::new();
    let worker = serve_node_worker(
        &home,
        REQUEST,
        &mut output,
        cancel.clone(),
        async |_, adapter_cancel| {
            started.notify_one();
            adapter_cancel.cancelled().await;
            stopped.store(true, Ordering::SeqCst);
            timeout(false)
        },
        |_, _| false,
    );
    let interrupt = async {
        started.notified().await;
        cancel.cancel();
    };
    let (result, ()) = tokio::join!(worker, interrupt);
    assert!(matches!(result, Err(WorkerError::Cancelled)));
    assert!(stopped.load(Ordering::SeqCst));
    assert!(output.is_empty());
}

#[tokio::test]
async fn private_payload_rejection_has_fixed_text_and_host_home_cannot_be_overridden() {
    let fixture = GuestFixture::new();
    let home = fixture.verify();
    let mut request = private_request();
    request
        .input
        .agent_environment
        .insert("HOME".into(), "/unapproved/home".into());
    assert!(matches!(
        encode_worker_request(&request),
        Err(WorkerError::GuestRefused)
    ));
    request.input.agent_environment.clear();
    let mut output = Vec::new();
    serve_node_worker(
        &home,
        encode_worker_request(&request).unwrap().as_slice(),
        &mut output,
        CancellationToken::new(),
        async |_, _| collect_worker_output(&framed(&[RESULT]), false).unwrap(),
        |_, _| false,
    )
    .await
    .unwrap();
    let response = collect_worker_output(&capture(output), true).unwrap();
    assert!(
        matches!(response.terminal, WorkerRecord::Rejected { rejection, vendor_session_id: None } if rejection == PRIVATE_REJECTION)
    );
}

#[tokio::test]
async fn projected_credential_echoes_are_refused_in_retained_private_output() {
    for (location, literal) in [
        ("nested-value", "fixture-credential-123"),
        ("nested-key", "fixture-credential-123"),
        ("provider", "fixture-credential-123"),
        ("model", "fixture-credential-123"),
        ("routing", "fixture-credential-123"),
        ("escaped", "fixture\"line\n雪"),
        ("decoded", "fixture\"line\n雪"),
        ("short", "q"),
        ("number", "728179"),
        ("boolean", "true"),
        ("null", "null"),
        ("routing-boolean", "false"),
        ("usage-number", "728179"),
    ] {
        let fixture = GuestFixture::new();
        let home = fixture.verify();
        let mut request = private_request();
        request.input.node.output.as_mut().unwrap().json_schema = Some(json!({
            "type": "object", "additionalProperties": true
        }));
        request.credentials = Some(vec![WorkerCredential {
            home_path: ".fixture/credential".into(),
            value: literal.into(),
        }]);
        let frame = Zeroizing::new(encode_worker_request(&request).unwrap());
        let projected = fixture.home.join(".fixture/credential");
        let mut output = Vec::new();
        serve_node_worker(
            &home,
            frame.as_slice(),
            &mut output,
            CancellationToken::new(),
            async |request, _| {
                assert!(request.credentials.is_none());
                let echoed = Zeroizing::new(fs::read_to_string(&projected).unwrap());
                assert_eq!(echoed.as_str(), literal);
                let mut response = collect_worker_output(&framed(&[EVENT, RESULT]), false).unwrap();
                let WorkerRecord::Result { output, .. } = &mut response.terminal else {
                    unreachable!();
                };
                match location {
                    "nested-value" | "decoded" | "short" => {
                        output.payload.insert(
                            "outer".into(),
                            json!([{"inner": format!("left-{}-right", echoed.as_str())}]),
                        );
                    }
                    "nested-key" => {
                        output.payload.insert(
                            "outer".into(),
                            json!([{(format!("left-{}-right", echoed.as_str())): true}]),
                        );
                    }
                    "provider" => output.provider = format!("left-{}-right", echoed.as_str()),
                    "model" => output.model = echoed.to_string(),
                    "routing" => {
                        output.when.insert(echoed.to_string(), true);
                    }
                    "escaped" => {
                        let encoded =
                            Zeroizing::new(serde_json::to_string(echoed.as_str()).unwrap());
                        output
                            .payload
                            .insert("encoded".into(), Value::String(encoded.to_string()));
                    }
                    "number" | "boolean" | "null" => {
                        output.when.clear();
                        output.payload.insert(
                            "outer".into(),
                            Value::Array(vec![serde_json::from_str(echoed.as_str()).unwrap()]),
                        );
                    }
                    "routing-boolean" => {
                        output
                            .when
                            .insert("controlled".into(), echoed.parse().unwrap());
                    }
                    "usage-number" => {
                        output.usage = Some(
                            serde_json::from_value(json!({
                                "totalTokens": echoed.parse::<u64>().unwrap(), "providerRaw": {}
                            }))
                            .unwrap(),
                        );
                    }
                    _ => unreachable!(),
                }
                response
            },
            |_, _| panic!("echoing payload reached the schema validator"),
        )
        .await
        .unwrap();
        assert_eq!(
            output.strip_suffix(b"\n"),
            Some(br#"{"version":2,"kind":"rejected","rejection":"ephemeral agent output contract rejected"}"#.as_slice()),
            "{location}",
        );
    }
}

#[tokio::test]
async fn unrelated_json_scalars_pass_private_output_with_a_projected_credential() {
    let fixture = GuestFixture::new();
    let home = fixture.verify();
    let mut request = private_request();
    request.credentials = Some(vec![WorkerCredential {
        home_path: ".fixture/credential".into(),
        value: "728179".into(),
    }]);
    let frame = Zeroizing::new(encode_worker_request(&request).unwrap());
    let literals = json!([42, true, false, null]);
    let projected = fixture.home.join(".fixture/credential");
    let mut output = Vec::new();
    serve_node_worker(
        &home,
        frame.as_slice(),
        &mut output,
        CancellationToken::new(),
        async |_, _| {
            assert_eq!(fs::read(&projected).unwrap(), b"728179");
            let mut response = collect_worker_output(&framed(&[RESULT]), false).unwrap();
            let WorkerRecord::Result { output, .. } = &mut response.terminal else {
                unreachable!()
            };
            output.payload.insert("scalars".into(), literals.clone());
            response
        },
        |_, payload| payload["scalars"] == literals,
    )
    .await
    .unwrap();
    let response = collect_worker_output(&capture(output), true).unwrap();
    assert!(
        matches!(response.terminal, WorkerRecord::Result { output, .. } if output.payload["scalars"] == literals)
    );
}

#[test]
fn private_credential_scan_fails_closed_on_excessive_nesting() {
    let response = collect_worker_output(&framed(&[RESULT]), false).unwrap();
    let WorkerRecord::Result { mut output, .. } = response.terminal else {
        unreachable!();
    };
    let credential = WorkerCredential {
        home_path: "fixture".into(),
        value: "fixture-credential-123".into(),
    };
    let mut nested = Value::Null;
    for _ in 0..129 {
        nested = Value::Array(vec![nested]);
    }
    output.payload.insert("nested".into(), nested);
    assert!(!privacy::credential_free(&output, &[credential]));
}

#[test]
fn embedded_json_is_sorted_and_typed_fields_keep_their_order() {
    let unsorted = r#"{"z":1,"a":{"y":2,"b":[{"d":3,"c":4}]}}"#;
    let sorted = r#"{"a":{"b":[{"c":4,"d":3}],"y":2},"z":1}"#;
    let request = |json: &str, output: &str, node: &str| {
        format!(
            r#"{{"version":4,"capabilities":["validation-rejection"],"input":{{"node":{{"id":"fixture","model":"fixture-model","output":{{"jsonSchema":{json},{output}}},{node}}},"promptText":"invented","arguments":{json},"mergedVariables":{json},"agentEnvironment":{{}},"executionIndex":1,"output":{json},"mcpServers":[]}},"supervisorMode":false}}"#
        )
    };
    let input = request(unsorted, r#""zz":1,"aa":2"#, r#""yy":1,"bb":2"#);
    let expected = request(sorted, r#""aa":2,"zz":1"#, r#""bb":2,"yy":1"#);
    let encoded = encode_worker_request(&read_worker_request(input.as_bytes()).unwrap()).unwrap();
    assert_eq!(String::from_utf8(encoded).unwrap(), format!("{expected}\n"));

    for template in [
        r#"{"version":2,"kind":"event","event":{"provider":"p","eventType":"e","isDelta":false,"usage":JSON,"metadata":JSON,"activity":JSON}}"#,
        r#"{"version":2,"kind":"result","output":{"provider":"p","model":"m","promptText":"","completionPassed":true,"when":{"always":true},"payload":JSON,"usage":{"providerRaw":JSON}}}"#,
    ] {
        let record = decode_record(template.replace("JSON", unsorted).as_bytes(), false).unwrap();
        assert_eq!(
            String::from_utf8(encode_record(&record).unwrap()).unwrap(),
            format!("{}\n", template.replace("JSON", sorted))
        );
    }
}
