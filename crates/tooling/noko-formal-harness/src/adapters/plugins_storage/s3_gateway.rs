mod server_probe;
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Storage.S3Gateway";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "verifyInboundPresigned",
        kind: AdapterKind::Relational {
            call: verify_presigned,
            relation: equal,
            why: "mac-decided-by-rust",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "nextChunk",
        kind: AdapterKind::Relational {
            call: next_chunk,
            relation: equal,
            why: "A loopback server witness checks frame limits; per-vector outcomes use bounded pre-accepted ChunkReader inputs.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "verifyInboundHeader",
        kind: AdapterKind::Relational {
            call: verify_header,
            relation: equal,
            why: "mac-decided-by-rust",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "validTimestampFields",
        kind: AdapterKind::Relational {
            call: timestamp,
            relation: equal,
            why: "fixed-width decimal timestamp fields",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "authorize",
        kind: AdapterKind::Relational {
            call: authorize,
            relation: equal,
            why: "supported operation names map to production operation variants",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "decodePageToken",
        kind: AdapterKind::Relational {
            call: page_token,
            relation: equal,
            why: "mac-decided-by-rust",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "sigv4Policy",
        kind: AdapterKind::Direct { call: sigv4 },
    },
    AdapterEntry {
        module: MODULE,
        function: "validBucketName",
        kind: AdapterKind::Direct { call: bucket },
    },
    AdapterEntry {
        module: MODULE,
        function: "validObjectKey",
        kind: AdapterKind::Direct { call: object_key },
    },
    AdapterEntry {
        module: MODULE,
        function: "validSimpleIdentifier",
        kind: AdapterKind::Direct { call: identifier },
    },
    AdapterEntry {
        module: MODULE,
        function: "parsePrincipalId",
        kind: AdapterKind::Direct { call: principal_id },
    },
    AdapterEntry {
        module: MODULE,
        function: "parseVersionToken",
        kind: AdapterKind::Direct {
            call: version_token,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "parseEntityTag",
        kind: AdapterKind::Direct { call: entity_tag },
    },
    AdapterEntry {
        module: MODULE,
        function: "mapError",
        kind: AdapterKind::Direct { call: map_error },
    },
    AdapterEntry {
        module: MODULE,
        function: "validCredentialEntry",
        kind: AdapterKind::Direct { call: credential },
    },
    AdapterEntry {
        module: MODULE,
        function: "validListener",
        kind: AdapterKind::Direct { call: listener },
    },
    AdapterEntry {
        module: MODULE,
        function: "acceptChunk",
        kind: AdapterKind::Relational {
            call: chunk,
            relation: equal,
            why: "A loopback server witness checks frame limits; per-vector outcomes use bounded ChunkReader inputs.",
        },
    },
];

fn verify_presigned(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::{InboundCredential, PrincipalId, SecretBytes};
    use noko_plugin_s3_sigv4::{SigningRequest, verify_inbound_presigned};
    crate::canon::exact_keys(
        v,
        &[
            "futureSkew",
            "elapsed",
            "ttl",
            "regionOk",
            "payload",
            "host",
            "canonical",
            "macOk",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let n =
        |k: &str| crate::canon::decode_u64(&v[k]).map_err(|e| AdapterError::Decode(e.to_string()));
    let flag = |k: &str| v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let (future, elapsed, ttl) = (n("futureSkew")?, n("elapsed")?, n("ttl")?);
    if future > 1_000_000 || elapsed > 1_000_000 || (future != 0 && elapsed != 0) {
        return Err(AdapterError::Domain(
            "bounded mutually exclusive times".into(),
        ));
    }
    let payload = match text(&v["payload"], "kind")? {
        "unsigned" => "UNSIGNED-PAYLOAD",
        "sha256" => "0000000000000000000000000000000000000000000000000000000000000000",
        "streaming" => "STREAMING-AWS4-HMAC-SHA256-PAYLOAD",
        "other" => "invalid",
        _ => return Err(AdapterError::Decode("payload".into())),
    };
    let signed = if payload == "UNSIGNED-PAYLOAD" {
        "host"
    } else {
        "host;x-amz-content-sha256"
    };
    let secret = SecretBytes::new(b"synthetic test secret".to_vec());
    let credential = InboundCredential {
        access_key_id: "test".into(),
        secret_access_key: secret,
        principal_id: PrincipalId::parse("principal")
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    };
    let mut request = SigningRequest {
        method: "GET".into(),
        raw_path: "/object".into(),
        raw_query: format!(
            "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=test%2F20200101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20200101T000000Z&X-Amz-Expires={ttl}&X-Amz-SignedHeaders={signed}"
        ),
        headers: vec![("host".into(), "example.test".into())],
    };
    if signed != "host" {
        request
            .headers
            .push(("x-amz-content-sha256".into(), payload.into()));
    }
    let signature = noko_plugin_s3_sigv4::formal_hooks::request_signature(
        &request,
        credential.secret_access_key.expose(),
        &signed.split(';').collect::<Vec<_>>(),
        payload,
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    request
        .raw_query
        .push_str(&format!("&X-Amz-Signature={signature}"));
    if !flag("host")? {
        request.raw_query = request
            .raw_query
            .replace("SignedHeaders=host", "SignedHeaders=missing");
    }
    if !flag("canonical")? {
        request.raw_path = "/%".into();
    }
    if !flag("macOk")? {
        request.raw_query.push('0');
    }
    let now = chrono::DateTime::from_timestamp(1_577_836_800 + elapsed as i64 - future as i64, 0)
        .ok_or_else(|| AdapterError::Domain("timestamp".into()))?;
    let regions = [if flag("regionOk")? {
        "us-east-1"
    } else {
        "other"
    }
    .into()];
    Ok(json!(
        verify_inbound_presigned(&request, &credential, &regions, now).is_ok()
    ))
}

fn next_chunk(v: &Value) -> Result<Value, AdapterError> {
    server_probe::check()?;
    crate::canon::exact_keys(v, &["total", "chunk", "maxObject", "maxChunk"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let n =
        |k: &str| crate::canon::decode_u64(&v[k]).map_err(|e| AdapterError::Decode(e.to_string()));
    let (total, cap, max) = (n("total")?, n("maxObject")?, n("maxChunk")?);
    let chunk = if v["chunk"].is_null() {
        None
    } else {
        Some(n("chunk")?)
    };
    if total > 4096 || chunk.is_some_and(|n| n > 4096) || total > cap || total > max {
        return Err(AdapterError::Domain(
            "bounded pre-accepted synthetic chunk".into(),
        ));
    }
    let mut chunks = vec![vec![0; total as usize]];
    if let Some(size) = chunk {
        chunks.push(vec![0; size as usize]);
    }
    let mut reader = noko_plugin_s3_core::ChunkReader::new(
        chunks,
        cap,
        usize::try_from(max).map_err(|_| AdapterError::Domain("maxChunk".into()))?,
    );
    reader
        .next_chunk()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(match reader.next_chunk() {
        Ok(None) => json!({"kind":"endOfInput","size":null,"newTotal":null}),
        Ok(Some(data)) => {
            json!({"kind":"chunk","size":data.len().to_string(),"newTotal":(total + data.len() as u64).to_string()})
        }
        Err(_) => json!({"kind":"tooLarge","size":null,"newTotal":null}),
    })
}

fn verify_header(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::{InboundCredential, PrincipalId, SecretBytes, UpstreamCredentials};
    use noko_plugin_s3_sigv4::{SigningRequest, sign_upstream_request, verify_inbound_header};
    crate::canon::exact_keys(
        v,
        &[
            "skew",
            "regionOk",
            "payload",
            "host",
            "date",
            "contentSha",
            "canonical",
            "macOk",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let skew =
        crate::canon::decode_u64(&v["skew"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if skew > 1_000_000 {
        return Err(AdapterError::Domain("bounded skew".into()));
    }
    let flag = |k: &str| v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let payload = match text(&v["payload"], "kind")? {
        "unsigned" => "UNSIGNED-PAYLOAD",
        "sha256" => "0000000000000000000000000000000000000000000000000000000000000000",
        "streaming" => "STREAMING-AWS4-HMAC-SHA256-PAYLOAD",
        "other" => "invalid",
        _ => return Err(AdapterError::Decode("payload".into())),
    };
    let secret = SecretBytes::new(b"synthetic test secret".to_vec());
    let upstream = UpstreamCredentials {
        access_key_id: "test".into(),
        secret_access_key: secret.clone(),
    };
    let inbound = InboundCredential {
        access_key_id: "test".into(),
        secret_access_key: secret,
        principal_id: PrincipalId::parse("principal")
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    };
    let mut request = SigningRequest {
        method: "GET".into(),
        raw_path: "/bucket/key".into(),
        raw_query: String::new(),
        headers: vec![
            ("host".into(), "example.test".into()),
            ("x-amz-date".into(), "20200101T000000Z".into()),
            ("x-amz-content-sha256".into(), "UNSIGNED-PAYLOAD".into()),
        ],
    };
    if payload == "UNSIGNED-PAYLOAD" || payload.starts_with('0') {
        request.headers[2].1 = payload.into();
    }
    let mut auth = sign_upstream_request(&request, &upstream, "us-east-1")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if !flag("host")? {
        auth = auth.replace("host;", "");
    }
    if !flag("date")? {
        auth = auth.replace(";x-amz-date", "");
    }
    if !flag("contentSha")? {
        auth = auth.replace("x-amz-content-sha256;", "");
    }
    if !flag("macOk")? {
        auth.push('0');
    }
    request.headers[2].1 = payload.into();
    if !flag("canonical")? {
        request.raw_path = "/%".into();
    }
    request.headers.push(("authorization".into(), auth));
    let now = chrono::DateTime::from_timestamp(1_577_836_800 + skew as i64, 0)
        .ok_or_else(|| AdapterError::Domain("timestamp".into()))?;
    let regions = [if flag("regionOk")? {
        "us-east-1"
    } else {
        "other"
    }
    .into()];
    Ok(json!(
        verify_inbound_header(&request, &inbound, &regions, now).is_ok()
    ))
}

fn timestamp(v: &Value) -> Result<Value, AdapterError> {
    let keys = ["year", "month", "day", "hour", "minute", "second"];
    crate::canon::exact_keys(v, &keys).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let values = keys
        .iter()
        .map(|key| {
            crate::canon::decode_u64(&v[*key]).map_err(|e| AdapterError::Decode(e.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    if values[0] > 9999 || values[1..].iter().any(|n| *n > 99) {
        return Err(AdapterError::Domain("fixed-width timestamp".into()));
    }
    let s = format!(
        "{:04}{:02}{:02}T{:02}{:02}{:02}Z",
        values[0], values[1], values[2], values[3], values[4], values[5]
    );
    Ok(json!(
        noko_plugin_s3_sigv4::formal_hooks::parse_timestamp(&s).is_ok()
    ))
}

fn bytes(input: &Value, field: &str) -> Result<Vec<u8>, AdapterError> {
    crate::canon::exact_keys(input, &[field]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    input[field]
        .as_array()
        .ok_or_else(|| AdapterError::Decode(field.into()))?
        .iter()
        .map(|v| {
            let n = crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))?;
            u8::try_from(n).map_err(|_| AdapterError::Decode("byte".into()))
        })
        .collect()
}
fn bucket(input: &Value) -> Result<Value, AdapterError> {
    let data = bytes(input, "name")?;
    let value =
        std::str::from_utf8(&data).map_err(|_| AdapterError::Domain("UTF-8 names".into()))?;
    Ok(json!(noko_plugin_s3_core::BucketName::parse(value).is_ok()))
}
fn object_key(input: &Value) -> Result<Value, AdapterError> {
    let data = bytes(input, "key")?;
    let value =
        std::str::from_utf8(&data).map_err(|_| AdapterError::Domain("UTF-8 keys".into()))?;
    Ok(json!(noko_plugin_s3_core::ObjectKey::parse(value).is_ok()))
}

fn identifier(v: &Value) -> Result<Value, AdapterError> {
    let data = bytes(v, "s")?;
    let text =
        std::str::from_utf8(&data).map_err(|_| AdapterError::Domain("UTF-8 identifiers".into()))?;
    Ok(json!(
        noko_plugin_s3_core::PrincipalId::parse(text).is_ok()
            && noko_plugin_s3_core::VersionToken::parse(text).is_ok()
            && noko_plugin_s3_core::EntityTag::parse(text).is_ok()
    ))
}
fn identifier_text(v: &Value) -> Result<String, AdapterError> {
    String::from_utf8(bytes(v, "s")?).map_err(|_| AdapterError::Domain("UTF-8 identifiers".into()))
}
fn principal_id(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_s3_core::PrincipalId::parse(&identifier_text(v)?).is_ok()
    ))
}
fn version_token(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_s3_core::VersionToken::parse(&identifier_text(v)?).is_ok()
    ))
}
fn entity_tag(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_s3_core::EntityTag::parse(&identifier_text(v)?).is_ok()
    ))
}
fn map_error(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::BackendError;
    crate::canon::exact_keys(v, &["kind"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let error = match text(v, "kind")? {
        "invalidArgument" => BackendError::InvalidArgument,
        "invalidBucketName" => BackendError::InvalidBucketName,
        "invalidObjectKey" => BackendError::InvalidObjectKey,
        "noSuchBucket" => BackendError::NoSuchBucket,
        "noSuchKey" => BackendError::NoSuchKey,
        "bucketAlreadyExists" => BackendError::BucketAlreadyExists,
        "preconditionFailed" => BackendError::PreconditionFailed,
        "notModified" => BackendError::NotModified,
        "invalidRange" => BackendError::InvalidRange,
        "entityTooLarge" => BackendError::EntityTooLarge,
        "checksumMismatch" => BackendError::ChecksumMismatch,
        "accessDenied" => BackendError::AccessDenied,
        "unavailable" => BackendError::Unavailable,
        "internal" => BackendError::Internal,
        _ => return Err(AdapterError::Decode("kind".into())),
    };
    let response = noko_plugin_s3_app::formal_hooks::map_error(error);
    let body =
        std::str::from_utf8(response.body()).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let code = body
        .split_once("<Code>")
        .and_then(|(_, s)| s.split_once("</Code>"))
        .map(|(s, _)| s)
        .ok_or_else(|| AdapterError::Rust("missing XML error code".into()))?;
    Ok(json!({"status": response.status().as_u16().to_string(), "code": code}))
}
fn credential(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["id", "secret"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let get = |k: &str| bytes(&json!({k: v[k]}), k);
    let id = get("id")?;
    let secret = get("secret")?;
    let id = std::str::from_utf8(&id).map_err(|_| AdapterError::Domain("UTF-8 id".into()))?;
    let secret =
        std::str::from_utf8(&secret).map_err(|_| AdapterError::Domain("UTF-8 secret".into()))?;
    Ok(json!(noko_plugin_s3_credfile::formal_hooks::valid_entry(
        id, secret
    )))
}
fn listener(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["plaintext", "loopback", "cert", "key"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let b = |k: &str| v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let c: noko_plugin_s3_config::S3Config = serde_json::from_value(json!({"listener":{"bindAddr":if b("loopback")? {"127.0.0.1:9000"} else {"0.0.0.0:9000"},"developmentPlaintext":b("plaintext")?,"tlsCertPath":b("cert")?.then_some("cert"),"tlsKeyPath":b("key")?.then_some("key")},"limits":{"maxHeaderBytes":1024,"maxObjectBytes":1024,"maxChunkBytes":128,"maxInFlightBytes":2048,"maxConcurrentRequests":2,"maxXmlBytes":1024},"addressingStyles":["path"],"backend":{"kind":"posix","rootDir":"/tmp/data","layoutPolicy":"managedPrivateLayout","durabilityMode":"strict"}})).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(c.validate().is_ok()))
}
fn equal(_: &Value, model: &Value, actual: &Value) -> bool {
    model == actual
}
fn chunk(v: &Value) -> Result<Value, AdapterError> {
    server_probe::check()?;
    crate::canon::exact_keys(v, &["total", "chunk", "maxObject", "maxChunk"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let n =
        |k: &str| crate::canon::decode_u64(&v[k]).map_err(|e| AdapterError::Decode(e.to_string()));
    let (total, size, cap, max) = (n("total")?, n("chunk")?, n("maxObject")?, n("maxChunk")?);
    if total > 4096 || size > 4096 || total > cap || total > max {
        return Err(AdapterError::Domain("bounded pre-accepted chunk".into()));
    }
    let max = usize::try_from(max).map_err(|_| AdapterError::Domain("maxChunk".into()))?;
    let mut reader = noko_plugin_s3_core::ChunkReader::new(
        vec![vec![0; total as usize], vec![0; size as usize]],
        cap,
        max,
    );
    reader
        .next_chunk()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(reader.next_chunk().is_ok()))
}

fn text<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()))
}
fn op(s: &str) -> Result<noko_plugin_s3_core::Operation, AdapterError> {
    use noko_plugin_s3_core::Operation;
    match s {
        "listBuckets" => Ok(Operation::ListBuckets),
        "headBucket" => Ok(Operation::HeadBucket),
        "listObjectsV2" | "list" => Ok(Operation::ListObjectsV2),
        "headObject" => Ok(Operation::HeadObject),
        "getObject" | "get" => Ok(Operation::GetObject),
        "putObject" | "put" => Ok(Operation::PutObject),
        "deleteObject" | "delete" => Ok(Operation::DeleteObject),
        _ => Err(AdapterError::Domain("unsupported operation".into())),
    }
}
fn optional(v: &Value, k: &str) -> Result<Option<String>, AdapterError> {
    match &v[k] {
        Value::Null => Ok(None),
        Value::String(s) => Ok(Some(s.clone())),
        _ => Err(AdapterError::Decode(k.into())),
    }
}
fn authorize(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_authz::{AuthorizationPolicy, Grant};
    crate::canon::exact_keys(v, &["grants", "principal", "operation", "bucket", "key"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let grants = v["grants"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("grants".into()))?
        .iter()
        .map(|g| {
            crate::canon::exact_keys(g, &["principal", "operation", "bucket", "keyPrefix"])
                .map_err(|e| AdapterError::Decode(e.to_string()))?;
            Ok(Grant {
                principal: text(g, "principal")?.into(),
                operation: op(text(g, "operation")?)?,
                bucket: text(g, "bucket")?.into(),
                key_prefix: optional(g, "keyPrefix")?,
            })
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let policy =
        AuthorizationPolicy::new(grants).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let key = optional(v, "key")?;
    Ok(json!(policy.authorize(
        text(v, "principal")?,
        op(text(v, "operation")?)?,
        text(v, "bucket")?,
        key.as_deref()
    )))
}
fn scope(v: &Value) -> Result<noko_plugin_s3_pagetoken::PageTokenScope, AdapterError> {
    crate::canon::exact_keys(
        v,
        &[
            "backend",
            "principal",
            "operation",
            "bucket",
            "grantPrefix",
            "requestedPrefix",
            "delimiter",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(noko_plugin_s3_pagetoken::PageTokenScope {
        backend: text(v, "backend")?.into(),
        principal: text(v, "principal")?.into(),
        operation: text(v, "operation")?.into(),
        bucket: text(v, "bucket")?.into(),
        grant_prefix: text(v, "grantPrefix")?.into(),
        requested_prefix: text(v, "requestedPrefix")?.into(),
        delimiter: text(v, "delimiter")?.into(),
    })
}
fn page_token(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::PaginationKeyRing;
    use noko_plugin_s3_pagetoken::PageTokenCodec;
    crate::canon::exact_keys(
        v,
        &["expected", "actual", "now", "expiry", "canonical", "macOk"],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let expected = scope(&v["expected"])?;
    let actual = scope(&v["actual"])?;
    let n =
        |k: &str| crate::canon::decode_u64(&v[k]).map_err(|e| AdapterError::Decode(e.to_string()));
    let (now, expiry) = (n("now")?, n("expiry")?);
    let shift = 900u64.saturating_sub(now.min(expiry));
    let encode = expiry
        .checked_add(shift)
        .and_then(|x| x.checked_sub(900))
        .ok_or_else(|| AdapterError::Domain("expiry range".into()))?;
    let decode = now
        .checked_add(shift)
        .ok_or_else(|| AdapterError::Domain("now range".into()))?;
    let codec = PageTokenCodec::new(PaginationKeyRing {
        active_key_id: "test".into(),
        keys: [("test".into(), [7; 32].into())].into_iter().collect(),
    })
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut token = codec
        .encode(&actual, "cursor", encode)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let flag = |k: &str| v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    if !flag("macOk")? {
        let index = token
            .find('.')
            .ok_or_else(|| AdapterError::Rust("token format".into()))?
            + 1;
        let ch = if &token[index..index + 1] == "A" {
            "B"
        } else {
            "A"
        };
        token.replace_range(index..index + 1, ch);
    }
    if !flag("canonical")? {
        token.push('=');
    }
    Ok(json!(codec.decode(&token, &expected, decode).is_ok()))
}
fn sigv4(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_sigv4::{PayloadPolicy, verify_sigv4_policy};
    crate::canon::exact_keys(v, &["skew", "ttl", "regionOk", "payload"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let skew =
        crate::canon::decode_u64(&v["skew"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let ttl = if v["ttl"].is_null() {
        None
    } else {
        Some(crate::canon::decode_u64(&v["ttl"]).map_err(|e| AdapterError::Decode(e.to_string()))?)
    };
    let region = v["regionOk"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("regionOk".into()))?;
    crate::canon::exact_keys(&v["payload"], &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&v["payload"]["fields"], &[])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let p = match text(&v["payload"], "kind")? {
        "unsigned" => PayloadPolicy::UnsignedPayload,
        "sha256" => PayloadPolicy::Sha256Hex64("0".repeat(64)),
        "streaming" => PayloadPolicy::Streaming,
        "other" => PayloadPolicy::Other(String::new()),
        _ => return Err(AdapterError::Decode("payload".into())),
    };
    let regions = [if region {
        "r".to_owned()
    } else {
        "x".to_owned()
    }];
    Ok(json!(
        verify_sigv4_policy(skew, ttl, "r", &regions, &p).is_ok()
    ))
}
