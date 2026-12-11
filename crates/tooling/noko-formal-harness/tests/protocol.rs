mod common;

use noko_formal_harness::canon::{canonical_json, decode_i64, decode_u64, encode_i64, encode_u64};
use noko_formal_harness::pool::OraclePool;
use noko_formal_harness::protocol::{OracleReply, OracleRequest, decode_reply, encode_request};
use serde_json::json;
use std::time::Duration;

#[test]
fn protocol_and_canonical_numbers() {
    let request = OracleRequest {
        id: 1,
        module: "x".into(),
        function: "y".into(),
        args: json!({"z": 2, "a": 1}),
    };
    let encoded = encode_request(&request).unwrap();
    assert_eq!(
        encoded.trim_end(),
        r#"{"args":{"a":1,"z":2},"fn":"y","id":1,"module":"x"}"#
    );
    let parsed: serde_json::Value = serde_json::from_str(&encoded).unwrap();
    assert_eq!(parsed["fn"], "y");
    assert_eq!(canonical_json(&request.args), "{\"a\":1,\"z\":2}");
    assert!(matches!(
        decode_reply(r#"{"id":1,"ok":true,"result":42}"#),
        Ok(OracleReply::Ok { id: 1, .. })
    ));
    assert!(matches!(
        decode_reply(r#"{"id":2,"ok":false,"error":"unknown"}"#),
        Ok(OracleReply::Err { id: 2, error }) if error == "unknown"
    ));
    assert_eq!(decode_u64(&encode_u64(u64::MAX)).unwrap(), u64::MAX);
    for value in [i64::MIN, i64::MAX, 0] {
        assert_eq!(decode_i64(&encode_i64(value)).unwrap(), value);
    }
    for value in ["01", "+1", "-0", "18446744073709551616", ""] {
        assert!(decode_u64(&json!(value)).is_err());
    }
    for value in [
        "01",
        "+1",
        "-0",
        "9223372036854775808",
        "-9223372036854775809",
    ] {
        assert!(decode_i64(&json!(value)).is_err());
    }
}

#[test]
fn malformed_replies_are_rejected() {
    for line in [
        "",
        "{",
        r#"{"id":1,"ok":true}"#,
        r#"{"id":1,"ok":true,"result":0,"extra":1}"#,
        r#"{"id":1,"ok":false,"error":4}"#,
    ] {
        assert!(decode_reply(line).is_err(), "{line}");
    }
}

#[test]
fn live_unknown_module_and_function() {
    let config = common::config();
    if !config.live {
        return;
    }
    let pool = OraclePool::new(
        config.oracle_bin,
        vec![],
        config.workers,
        Duration::from_millis(config.timeout_ms),
    )
    .unwrap();
    for (id, module, function) in [(1, "missing", "x"), (2, "Foundation.Retry", "missing")] {
        let request = OracleRequest {
            id,
            module: module.into(),
            function: function.into(),
            args: json!({}),
        };
        assert!(
            matches!(pool.request(&request).unwrap(), OracleReply::Err { id: got, .. } if got == id)
        );
    }
}

#[test]
fn canonical_compound_shapes() {
    use noko_formal_harness::canon::{
        decode_except, encode_except, enum_kind, exact_keys, sorted_map,
    };
    assert!(sorted_map(&json!([["a", 1], ["b", 2]])).is_ok());
    assert!(sorted_map(&json!([["b", 2], ["a", 1]])).is_err());
    assert!(sorted_map(&json!([["a", 1], ["a", 2]])).is_err());
    assert!(exact_keys(&json!({"a": 1}), &["a"]).is_ok());
    assert!(exact_keys(&json!({"a": 1, "b": 2}), &["a"]).is_err());
    assert_eq!(enum_kind(&json!({"kind": "none"})).unwrap(), "none");
    assert_eq!(
        decode_except(&encode_except(Ok(json!(1)))).unwrap(),
        Ok(&json!(1))
    );
    assert!(decode_except(&json!({"ok": 1, "error": "x"})).is_err());
}
