use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_webhooky_core::{
    Record, RelayIngestResult, ingest_relay_record, reconnect_backoff,
};
use noko_plugin_webhooky_verify::{
    SignatureProfile, SignedMessage, VerifyError, VerifyInput, encode_signed_message,
    verify_signature,
};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.SocialWebApple.WebhookySecurity";
macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! hook {
    ($item:literal, $reason:literal) => {
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-webhooky-verify",
            item: $item,
            why: $reason,
        })
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("testInput", AdapterKind::Exempt(Exemption::ModelFixture)),
    entry!(
        "deriveReplayId",
        hook!(
            "verify_and_record",
            "Replay identity is computed inside the durable transaction workflow and is not exposed."
        )
    ),
    entry!(
        "verifyHmacRequest",
        AdapterKind::Relational {
            call: verify,
            relation: verify_decision,
            why: "Translate the identity-MAC fixture into real HMAC bytes and compare verification decisions."
        }
    ),
    entry!(
        "pruneExpired",
        AdapterKind::Relational {
            call: replay_store,
            relation: replay_relation,
            why: "Exercise the SQLite replay transaction in a temporary store and compare the decision and resulting entries."
        }
    ),
    entry!(
        "verifyAndRecordWorkflow",
        AdapterKind::Relational {
            call: replay_store,
            relation: replay_relation,
            why: "Exercise the SQLite replay transaction in a temporary store and compare the decision and resulting entries."
        }
    ),
    entry!(
        "stepVerifyAndRecord",
        AdapterKind::Relational {
            call: replay_store,
            relation: replay_relation,
            why: "Exercise the SQLite replay transaction in a temporary store and compare the decision and resulting entries."
        }
    ),
    entry!(
        "hasError",
        hook!(
            "VerifyError",
            "The oracle helper checks a modeled Except value rather than a separately exposed Rust operation."
        )
    ),
    entry!(
        "ingestRelayRecord",
        AdapterKind::Relational {
            call: ingest,
            relation: relay_decision,
            why: "The model uses a fixture payload hash while Rust computes SHA-256 over canonical JSON; compare the decision and source-scoped key prefix."
        }
    ),
    entry!("testMac", AdapterKind::Exempt(Exemption::ModelFixture)),
    entry!("reconnectBackoff", AdapterKind::Direct { call: backoff }),
    entry!(
        "validDeliveryId",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "encodeSignedMessage"
        })
    ),
    entry!(
        "validFraming",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "encodeSignedMessage"
        })
    ),
    entry!("encodeSignedMessage", AdapterKind::Direct { call: encode }),
    entry!(
        "withinSkew",
        AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "verifyHmacRequest"
        })
    ),
    entry!(
        "isTerminal",
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-webhooky-core",
            item: "WebhookyError::is_terminal",
            why: "The public predicate accepts errors only; clean and canceled closes have no error counterpart, and catalog replay requires those outcomes."
        })
    ),
    entry!(
        "streamNextAction",
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-webhooky-stream",
            item: "stream",
            why: "Reconnect and cancellation decisions are embedded in the asynchronous stream loop."
        })
    ),
];
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    field(v, k)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    field(v, k)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn keys(v: &Value, k: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, k)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn natural(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(field(v, k)?).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn backoff(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["attempt", "initialMs", "maxMs"])?;
    let attempt = u32::try_from(natural(v, "attempt")?)
        .map_err(|_| AdapterError::Domain("attempt exceeds u32".into()))?;
    Ok(json!(
        reconnect_backoff(attempt, natural(v, "initialMs")?, natural(v, "maxMs")?).to_string()
    ))
}
fn ingest(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["cfg", "record"])?;
    let cfg = field(v, "cfg")?;
    let r = field(v, "record")?;
    keys(cfg, &["sourceId", "includeFetched"])?;
    keys(r, &["t", "fetched", "payloadHash"])?;
    let t = crate::canon::decode_i64(field(r, "t")?)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let payload = string(r, "payloadHash")?;
    let record: Record = serde_json::from_value(
        json!({"t": t, "fetched": boolean(r, "fetched")?, "payload": payload}),
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let result = match ingest_relay_record(
        string(cfg, "sourceId")?,
        &record,
        boolean(cfg, "includeFetched")?,
    ) {
        RelayIngestResult::DroppedFetched => json!({"kind":"droppedFetched"}),
        RelayIngestResult::Accepted(key) => json!({"kind":"accepted", "key":key}),
    };
    Ok(result)
}
fn relay_decision(input: &Value, actual: &Value, expected: &Value) -> bool {
    if actual.get("kind") != expected.get("kind") {
        return false;
    }
    match actual.get("kind").and_then(Value::as_str) {
        Some("droppedFetched") => true,
        Some("accepted") => input
            .get("cfg")
            .and_then(|c| c.get("sourceId"))
            .and_then(Value::as_str)
            .zip(actual.get("key").and_then(Value::as_str))
            .is_some_and(|(source, key)| key.starts_with(&format!("{source}:"))),
        _ => false,
    }
}
fn encode(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["profile", "msg"])?;
    let p = field(v, "profile")?;
    keys(p, &["kind", "fields"])?;
    keys(field(p, "fields")?, &[])?;
    let profile = match string(p, "kind")? {
        "svixV1" => SignatureProfile::SvixV1,
        "timestampBodyV1" => SignatureProfile::TimestampBodyV1,
        _ => return Err(AdapterError::Decode("profile".into())),
    };
    let msg = field(v, "msg")?;
    keys(msg, &["deliveryId", "timestamp", "body"])?;
    let id = match field(msg, "deliveryId")? {
        Value::Null => None,
        Value::String(s) => Some(s.as_str()),
        _ => return Err(AdapterError::Decode("deliveryId".into())),
    };
    let body = string(msg, "body")?;
    let message = SignedMessage {
        delivery_id: id,
        timestamp: natural(msg, "timestamp")?,
        body: body.as_bytes(),
    };
    let encoded = encode_signed_message(profile, &message)
        .map_err(|_| AdapterError::Domain("unsupported framing".into()))?;
    String::from_utf8(encoded)
        .map(Value::String)
        .map_err(|e| AdapterError::Rust(e.to_string()))
}

fn verify(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["inp"])?;
    let input = field(v, "inp")?;
    keys(
        input,
        &[
            "profile",
            "secret",
            "msg",
            "candidateSigs",
            "now",
            "maxSkew",
        ],
    )?;
    let p = field(input, "profile")?;
    keys(p, &["kind", "fields"])?;
    keys(field(p, "fields")?, &[])?;
    let profile = match string(p, "kind")? {
        "svixV1" => SignatureProfile::SvixV1,
        "timestampBodyV1" => SignatureProfile::TimestampBodyV1,
        _ => return Err(AdapterError::Decode("profile".into())),
    };
    let msg = field(input, "msg")?;
    keys(msg, &["deliveryId", "timestamp", "body"])?;
    let id = match field(msg, "deliveryId")? {
        Value::Null => None,
        Value::String(s) => Some(s.as_str()),
        _ => return Err(AdapterError::Decode("deliveryId".into())),
    };
    // Lean admits non-dot IDs that Rust rejects. Restrict to their shared framing domain.
    if id.is_some_and(|s| {
        !s.is_empty()
            && !s.contains('.')
            && !s
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    }) {
        return Err(AdapterError::Domain(
            "delivery ID outside shared framing domain".into(),
        ));
    }
    let message = SignedMessage {
        delivery_id: id,
        timestamp: natural(msg, "timestamp")?,
        body: string(msg, "body")?.as_bytes(),
    };
    let now = crate::canon::decode_i64(field(input, "now")?)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let skew = crate::canon::decode_i64(field(input, "maxSkew")?)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let skew = u64::try_from(skew).map_err(|_| AdapterError::Domain("negative skew".into()))?;
    let secret = string(input, "secret")?.as_bytes();
    let encoded = encode_signed_message(profile, &message).ok();
    let real_mac = encoded.as_ref().map(|m| {
        ring::hmac::sign(&ring::hmac::Key::new(ring::hmac::HMAC_SHA256, secret), m)
            .as_ref()
            .to_vec()
    });
    let candidates = field(input, "candidateSigs")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("candidateSigs".into()))?;
    let mut translated = Vec::new();
    for candidate in candidates {
        let pair = candidate
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| AdapterError::Decode("signature pair".into()))?;
        let version = pair[0]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("signature version".into()))?;
        let signature = pair[1]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("signature".into()))?;
        let matches = encoded
            .as_ref()
            .is_some_and(|m| m.as_slice() == signature.as_bytes());
        translated.push((
            version,
            if matches {
                real_mac.as_deref().unwrap_or(&[])
            } else {
                &[]
            },
        ));
    }
    let result = verify_signature(&VerifyInput {
        profile,
        secret,
        message,
        signatures: &translated,
        now,
        max_skew_secs: skew,
    });
    Ok(match result {
        Ok(()) => json!({"kind":"ok", "value":null}),
        Err(e) => {
            let name = match e {
                VerifyError::InvalidMessageFraming => "invalidMessageFraming",
                VerifyError::TimestampOutOfSkew => "timestampOutOfSkew",
                VerifyError::InvalidSignature => "invalidSignature",
                _ => return Err(AdapterError::Rust(e.to_string())),
            };
            json!({"kind":"error", "error":{"kind":name,"fields":{}}})
        }
    })
}
fn verify_decision(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn replay_store(v: &Value) -> Result<Value, AdapterError> {
    let store = field(v, "store")?;
    let entries = field(store, "entries")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("entries".into()))?;
    let cap = usize::try_from(natural(store, "maxCapacity")?)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = dir.path().join("replay.sqlite");
    // The replay store belongs to the webhooky plugin, which stays on the legacy
    // SQLite engine until its own migration wave; one engine per live file.
    let handle = noko_sqlitex::Database::open(
        &path,
        noko_sqlitex::OpenMode::ReadWriteCreate,
        &noko_sqlitex::SqliteOptions::writable_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let db = handle.connection();
    db.execute("CREATE TABLE replay (source_id TEXT NOT NULL, replay_id TEXT NOT NULL, expires_at INTEGER NOT NULL, PRIMARY KEY(source_id, replay_id))", []).map_err(|e| AdapterError::Rust(e.to_string()))?;
    for entry in entries {
        let expiry = crate::canon::decode_i64(field(entry, "expiresAt")?)
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        db.execute(
            "INSERT INTO replay VALUES (?1, ?2, ?3)",
            (
                string(entry, "sourceId")?,
                string(entry, "replayId")?,
                expiry,
            ),
        )
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    }
    if v.get("inp").is_none() {
        return prune_probe(v, &handle, &path, cap, entries.len());
    }
    let input = field(v, "inp")?;
    let p = field(input, "profile")?;
    let profile = match string(p, "kind")? {
        "svixV1" => SignatureProfile::SvixV1,
        "timestampBodyV1" => SignatureProfile::TimestampBodyV1,
        _ => return Err(AdapterError::Decode("profile".into())),
    };
    let msg = field(input, "msg")?;
    let id = match field(msg, "deliveryId")? {
        Value::Null => None,
        Value::String(s) => Some(s.as_str()),
        _ => return Err(AdapterError::Decode("deliveryId".into())),
    };
    let candidates = field(input, "candidateSigs")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("candidateSigs".into()))?
        .iter()
        .map(|pair| {
            let a = pair
                .as_array()
                .filter(|a| a.len() == 2)
                .ok_or_else(|| AdapterError::Decode("candidate".into()))?;
            Ok((
                a[0].as_str()
                    .ok_or_else(|| AdapterError::Decode("version".into()))?
                    .to_owned(),
                a[1].as_str()
                    .ok_or_else(|| AdapterError::Decode("signature".into()))?
                    .to_owned(),
            ))
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let timestamp = natural(msg, "timestamp")?;
    let body = string(msg, "body")?;
    let secret = string(input, "secret")?;
    let now = crate::canon::decode_i64(field(input, "now")?)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let skew = natural(input, "maxSkew")?;
    let retention = natural(v, "retentionSecs")?;
    let source = string(v, "sourceId")?;
    let message = SignedMessage {
        delivery_id: id,
        timestamp,
        body: body.as_bytes(),
    };
    let encoded = encode_signed_message(profile, &message).ok();
    // The model uses the encoded message itself as the hash fixture, whereas
    // the production store uses SHA-256. Translate the current message's ID
    // in both directions so preexisting replay entries exercise real lookups.
    let replay_ids = if profile == SignatureProfile::TimestampBodyV1 {
        encoded.as_ref().map(|encoded| {
            use std::fmt::Write as _;
            let model = format!("hash:{}", String::from_utf8_lossy(encoded));
            let mut actual = String::from("hash:");
            for byte in ring::digest::digest(&ring::digest::SHA256, encoded).as_ref() {
                let _ = write!(actual, "{byte:02x}");
            }
            (model, actual)
        })
    } else {
        None
    };
    if let Some((model, actual)) = &replay_ids {
        db.execute(
            "UPDATE replay SET replay_id = ?1 WHERE replay_id = ?2",
            (actual, model),
        )
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    }
    let mac = encoded.as_ref().map(|m| {
        ring::hmac::sign(
            &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, secret.as_bytes()),
            m,
        )
        .as_ref()
        .to_vec()
    });
    let signatures: Vec<_> = candidates
        .iter()
        .map(|(version, signature)| {
            (
                version.as_str(),
                if encoded
                    .as_ref()
                    .is_some_and(|m| m.as_slice() == signature.as_bytes())
                {
                    mac.as_deref().unwrap_or(&[])
                } else {
                    &[]
                },
            )
        })
        .collect();
    let input = VerifyInput {
        profile,
        secret: secret.as_bytes(),
        message,
        signatures: &signatures,
        now,
        max_skew_secs: skew,
    };
    let result =
        noko_plugin_webhooky_verify::verify_and_record(&input, source, &path, retention, cap);
    let decision = match result {
        Ok(()) => json!({"kind":"ok","value":null}),
        Err(e) => {
            let name = match e {
                VerifyError::InvalidMessageFraming => "invalidMessageFraming",
                VerifyError::TimestampOutOfSkew => "timestampOutOfSkew",
                VerifyError::InvalidSignature => "invalidSignature",
                VerifyError::InvalidRetention => "invalidRetention",
                VerifyError::ReplayDetected => "replayDetected",
                VerifyError::ReplayCacheSaturated => "replayCacheSaturated",
                _ => return Err(AdapterError::Rust(e.to_string())),
            };
            json!({"kind":"error","error":{"kind":name,"fields":{}}})
        }
    };
    let mut stmt = db
        .prepare(
            "SELECT source_id, replay_id, expires_at FROM replay ORDER BY source_id, replay_id",
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let rows = stmt.query_map([], |row| Ok(json!({"sourceId":row.get::<_, String>(0)?,"replayId":row.get::<_, String>(1)?,"expiresAt":row.get::<_, i64>(2)?.to_string()}))).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let entries = rows
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let entries: Vec<_> = entries
        .into_iter()
        .map(|mut entry| {
            if let Some((model, actual)) = &replay_ids
                && entry["replayId"].as_str() == Some(actual)
            {
                entry["replayId"] = json!(model);
            }
            entry
        })
        .collect();
    Ok(json!({"decision":decision,"store":{"maxCapacity":cap.to_string(),"entries":entries}}))
}

fn replay_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    let ok = json!({"kind":"ok","value":null});
    let (decision, store) = if expected.get("maxCapacity").is_some() {
        (&ok, expected)
    } else if let Some(pair) = expected.as_array().filter(|p| p.len() == 2) {
        (&pair[0], &pair[1])
    } else if expected.get("kind").and_then(Value::as_str) == Some("ok") {
        (&json!({"kind":"ok","value":null}), &expected["value"])
    } else {
        (expected, &actual["store"])
    };
    if &actual["decision"] != decision || actual["store"]["maxCapacity"] != store["maxCapacity"] {
        return false;
    }
    let Some(mut a) = actual["store"]["entries"].as_array().cloned() else {
        return false;
    };
    let Some(mut b) = store["entries"].as_array().cloned() else {
        return false;
    };
    a.sort_by_key(Value::to_string);
    b.sort_by_key(Value::to_string);
    a == b
}

fn prune_probe(
    v: &Value,
    handle: &noko_sqlitex::Database,
    path: &std::path::Path,
    cap: usize,
    size: usize,
) -> Result<Value, AdapterError> {
    let now = crate::canon::decode_i64(field(v, "now")?)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    // A wire timestamp is unsigned. For negative model times, sign timestamp
    // zero and widen the skew window enough to reach the requested time.
    let timestamp = u64::try_from(now).unwrap_or(0);
    let skew = if now < 0 { now.unsigned_abs() } else { 0 };
    let retention = skew.checked_mul(2).ok_or_else(|| {
        AdapterError::Domain("negative probe timestamp exceeds retention range".into())
    })?;
    let db = handle.connection();
    let source = "formal_probe_source";
    let exists: bool = db
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM replay WHERE source_id = ?1)",
            [source],
            |row| row.get(0),
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if exists {
        return Err(AdapterError::Domain(
            "probe source collides with fixture".into(),
        ));
    }
    let message = SignedMessage {
        delivery_id: Some("formal_probe"),
        timestamp,
        body: b"",
    };
    let encoded = encode_signed_message(SignatureProfile::SvixV1, &message)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mac = ring::hmac::sign(
        &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, b"probe"),
        &encoded,
    );
    let signatures = [("v1", mac.as_ref())];
    let input = VerifyInput {
        profile: SignatureProfile::SvixV1,
        secret: b"probe",
        message,
        signatures: &signatures,
        now,
        max_skew_secs: skew,
    };
    noko_plugin_webhooky_verify::verify_and_record(
        &input,
        source,
        path,
        retention,
        size.saturating_add(1),
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    db.execute("DELETE FROM replay WHERE source_id = ?1", [source])
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut stmt = db
        .prepare(
            "SELECT source_id, replay_id, expires_at FROM replay ORDER BY source_id, replay_id",
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let rows = stmt.query_map([], |row| Ok(json!({"sourceId":row.get::<_, String>(0)?,"replayId":row.get::<_, String>(1)?,"expiresAt":row.get::<_, i64>(2)?.to_string()}))).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let entries = rows
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(
        json!({"decision":{"kind":"ok","value":null},"store":{"maxCapacity":cap.to_string(),"entries":entries}}),
    )
}
