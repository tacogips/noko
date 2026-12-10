//! Observe the WebSocket frame bounds through the production frame implementation.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;

const MODULE: &str = "Plugins.Messaging.Webhooky";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "dedupeKey",
        kind: AdapterKind::Relational {
            call: dedupe_key,
            relation: dedupe_relation,
            why: "Compare the real SHA-256 digest to the oracle's unhashed timestamp and canonical payload.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "cliDedupeMatchesCore",
        kind: AdapterKind::Direct {
            call: cli_dedupe_matches_core,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "isTerminal",
        kind: AdapterKind::Direct { call: is_terminal },
    },
    AdapterEntry {
        module: MODULE,
        function: "readFrameAllowed",
        kind: AdapterKind::Relational {
            call: read_frame,
            relation: |_, actual, expected| actual == expected,
            why: "Exercise the real reader over an in-memory duplex stream and compare acceptance.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "writeFrameAllowed",
        kind: AdapterKind::Relational {
            call: write_frame,
            relation: |_, actual, expected| actual == expected,
            why: "Exercise the real writer over an in-memory duplex stream and compare acceptance.",
        },
    },
];

fn number(v: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))?)
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn runtime() -> Result<tokio::runtime::Runtime, AdapterError> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))
}
fn read_frame(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["length", "fin", "opcode"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let len = number(v, "length")?;
    let opcode = number(v, "opcode")?;
    let fin = v
        .get("fin")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("fin".into()))?;
    if opcode > 15 {
        return Err(AdapterError::Domain(
            "opcode outside four-bit wire domain".into(),
        ));
    }
    let mut header = vec![(if fin { 0x80 } else { 0 }) | opcode as u8];
    if len < 126 {
        header.push(len as u8);
    } else if len <= u16::MAX.into() {
        header.push(126);
        header.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        header.push(127);
        header.extend_from_slice(&len.to_be_bytes());
    }
    let accepted = runtime()?.block_on(async {
        let (mut sender, receiver) = tokio::io::duplex(8192);
        let writer = async move {
            if sender.write_all(&header).await.is_err() {
                return;
            }
            // Invalid headers are rejected before payload is read; bound allocations accordingly.
            if len <= 8 * 1024 * 1024 && (opcode < 8 || (fin && len <= 125)) {
                let payload = vec![0u8; len as usize];
                let _ = sender.write_all(&payload).await;
            }
        };
        let reader = noko_plugin_webhooky_stream::formal_hooks::read_frame(receiver);
        let (_, result) = tokio::join!(writer, reader);
        result.is_ok()
    });
    Ok(json!(accepted))
}
fn write_frame(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["length"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let len = number(v, "length")?;
    // The writer rejects sizes above 125 before inspecting the content.
    let bounded = usize::try_from(len.min(126)).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let accepted = runtime()?.block_on(async {
        let (sender, _receiver) = tokio::io::duplex(256);
        noko_plugin_webhooky_stream::formal_hooks::write_frame(sender, 10, &vec![0; bounded])
            .await
            .is_ok()
    });
    Ok(json!(accepted))
}

fn is_terminal(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["kind"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let kind = v
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    use noko_plugin_webhooky_core::WebhookyError;
    let error = match kind {
        "streamClosedByServer" => WebhookyError::StreamClosedByServer,
        "transport" => WebhookyError::Transport(String::new()),
        "invalidConfig" => WebhookyError::InvalidConfig(String::new()),
        "frameTooLarge" => WebhookyError::FrameTooLarge,
        _ => return Err(AdapterError::Domain("unknown Webhooky error kind".into())),
    };
    Ok(json!(error.is_terminal()))
}

fn text<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    v.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}

fn dedupe_key(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["source", "timestamp", "canonical"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let timestamp = crate::canon::decode_i64(&v["timestamp"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(noko_plugin_webhooky_core::dedupe_key(
        text(v, "source")?,
        timestamp,
        text(v, "canonical")?
    )))
}

fn dedupe_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    let Some((source, preimage)) = input
        .get("source")
        .and_then(Value::as_str)
        .zip(expected.as_str())
    else {
        return false;
    };
    let digest = ring::digest::digest(&ring::digest::SHA256, preimage.as_bytes());
    use std::fmt::Write as _;
    let mut hex = String::with_capacity(64);
    for byte in digest.as_ref() {
        let _ = write!(hex, "{byte:02x}");
    }
    actual
        .as_str()
        .is_some_and(|s| s == format!("{source}:{hex}"))
}

fn cli_dedupe_matches_core(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["source", "timestamp", "raw"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let source = text(v, "source")?;
    let timestamp = crate::canon::decode_i64(&v["timestamp"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let raw = text(v, "raw")?;
    let payload: Box<serde_json::value::RawValue> =
        serde_json::from_str(raw).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let canonical = noko_plugin_webhooky_core::canonical_json(&payload);
    let cli = noko_plugin_webhooky_cli::formal_hooks::cli_dedupe_key(source, timestamp, raw)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(
        cli == noko_plugin_webhooky_core::dedupe_key(source, timestamp, &canonical)
    ))
}
