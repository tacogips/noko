use noko_mesh::{framing::StreamClass, rpc::*};
use serde_json::json;

#[test]
fn batch_rejected() {
    assert_eq!(parse_message(br#"[]"#), Err(ErrorCode::InvalidRequest));
    assert_eq!(
        parse_message(br#"{"jsonrpc":"1.0","id":1,"method":"agent/hello","params":{}}"#),
        Err(ErrorCode::InvalidRequest)
    );
    assert_eq!(
        parse_message(br#"{"jsonrpc":"2.0","id":-1,"method":"agent/hello","params":{}}"#),
        Err(ErrorCode::InvalidRequest)
    );
    assert_eq!(
        parse_message(br#"{"jsonrpc":"2.0","id":1,"result":{},"error":{"code":1,"message":"x"}}"#),
        Err(ErrorCode::InvalidRequest)
    );
}
#[test]
fn legacy_task_submit_method_not_found() {
    assert_eq!(
        "task/submit".parse::<WireMethod>(),
        Err(ErrorCode::MethodNotFound)
    );
    assert_eq!(
        "agent/discover".parse::<WireMethod>(),
        Err(ErrorCode::MethodNotFound)
    );
}
#[test]
fn unknown_fields_rejected() {
    assert!(
        serde_json::from_value::<HeartbeatParams>(
            json!({"seq":1,"timestamp_ms":0,"epoch":1,"extra":true})
        )
        .is_err()
    );
}
#[test]
fn every_method_has_stream_class() {
    for method in WireMethod::ALL {
        assert_eq!(method.as_str().parse(), Ok(method));
        let class = method_stream_class(method);
        assert!(matches!(class, StreamClass::Control | StreamClass::Task));
    }
    assert_eq!(
        method_stream_class(WireMethod::DroneDelegate),
        StreamClass::Task
    );
    assert_eq!(
        method_stream_class(WireMethod::DroneAnswer),
        StreamClass::Control
    );
    assert!(!role_allowed_v2(
        NodeRole::Sub,
        NodeRole::Main,
        WireMethod::DroneDelegate
    ));
}
#[test]
fn error_codes_stable() {
    let codes = [
        ErrorCode::ParseError,
        ErrorCode::InvalidRequest,
        ErrorCode::MethodNotFound,
        ErrorCode::InvalidParams,
        ErrorCode::AuthRequired,
        ErrorCode::StaleSession,
        ErrorCode::StaleEpoch,
        ErrorCode::ConflictingBotAtEpoch,
        ErrorCode::WrongStreamClass,
        ErrorCode::FrameTooLarge,
        ErrorCode::RoleForbidden,
        ErrorCode::HopLimitExceeded,
        ErrorCode::PreReady,
        ErrorCode::UnsupportedVersion,
    ];
    assert_eq!(
        codes.map(ErrorCode::as_i64),
        [
            -32700, -32600, -32601, -32602, -32000, -32010, -32011, -32012, -32013, -32014, -32015,
            -32016, -32017, -32022
        ]
    );
}
#[test]
fn params_require_epoch() {
    assert!(serde_json::from_value::<HeartbeatParams>(json!({"seq":1,"timestamp_ms":0})).is_err());
    assert!(serde_json::from_value::<CancelParams>(json!({"task_id":"t","attempt_id":1})).is_err());
    assert!(
        serde_json::from_value::<HelloParams>(
            json!({"protocol_versions":[2],"env_id":"e","bot_id":"b","role":"main"})
        )
        .is_err()
    );
}

#[test]
fn attempt_ids_use_numeric_wire_encoding_across_rpc_and_artifacts() {
    let header = json!({"purpose":"output", "task_id":"task", "attempt_id":7, "sha256":"0".repeat(64), "byte_len":0, "media_type":"text/plain"});
    let artifact: noko_mesh::framing::ArtifactHeader = serde_json::from_value(header).unwrap();
    let cancel: CancelParams =
        serde_json::from_value(json!({"task_id":"task", "attempt_id":7, "epoch":1})).unwrap();
    assert_eq!(
        serde_json::to_value(&artifact).unwrap()["attempt_id"],
        json!(7)
    );
    assert_eq!(
        serde_json::to_value(&cancel).unwrap()["attempt_id"],
        json!(7)
    );
    assert!(
        serde_json::from_value::<CancelParams>(
            json!({"task_id":"task", "attempt_id":"7", "epoch":1})
        )
        .is_err()
    );
}

#[test]
fn mesh_wire_enums_use_snake_case() {
    use noko_mesh::rpc::{
        AnswerResult, BundlePushResult, CancelResult, DelegateAck, EscalateResult, NodeRole,
        PluginTier, RejectReason, ResultAck, WorkspaceMode,
    };
    assert_eq!(serde_json::to_value(NodeRole::Main).unwrap(), "main");
    assert_eq!(
        serde_json::to_value(BundlePushResult::AlreadyCached).unwrap(),
        "already_cached"
    );
    assert_eq!(serde_json::to_value(PluginTier::Read).unwrap(), "read");
    assert_eq!(
        serde_json::to_value(WorkspaceMode::GitBundleDelta).unwrap(),
        "git_bundle_delta"
    );
    assert_eq!(
        serde_json::to_value(RejectReason::QuotaExhausted).unwrap(),
        "quota_exhausted"
    );
    assert_eq!(
        serde_json::to_value(DelegateAck::DuplicateInFlight).unwrap(),
        "duplicate_in_flight"
    );
    assert_eq!(
        serde_json::to_value(CancelResult::CancelPending).unwrap(),
        "cancel_pending"
    );
    assert_eq!(
        serde_json::to_value(EscalateResult::Received).unwrap(),
        "received"
    );
    assert_eq!(
        serde_json::to_value(AnswerResult::AlreadyResolved).unwrap(),
        "already_resolved"
    );
    assert_eq!(
        serde_json::to_value(ResultAck::Duplicate).unwrap(),
        "duplicate"
    );
}
