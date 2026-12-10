use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_anydoc_core::{self as anydoc, ConverterSelection, ExecMode, Format};
use noko_plugin_s3_sigv4::{self as sigv4, PayloadPolicy};
use serde_json::{Value, json};
const MODULE: &str = "Plugins.SocialWebApple.S3AnydocPolicy";
macro_rules! entry {
    ($n:literal,$k:expr) => {
        AdapterEntry {
            module: MODULE,
            function: $n,
            kind: $k,
        }
    };
}
macro_rules! direct {
    ($n:literal,$f:ident) => {
        entry!($n, AdapterKind::Direct { call: $f })
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!(
        "checkRootWalk",
        AdapterKind::Relational {
            call: root_walk,
            relation: same_acceptance,
            why: "Real descriptor-relative filesystem operations are compared by acceptance; modeled paths are synthetic.",
        }
    ),
    entry!(
        "checkBoundedRead",
        AdapterKind::Relational {
            call: bounded_read,
            relation: same_acceptance,
            why: "Real files and a post-stat growth hook represent modeled file sizes; document-count policy belongs to the caller.",
        }
    ),
    direct!("selectConverter", select),
    direct!("verifySigV4Policy", verify),
    entry!(
        "authorizeS3",
        AdapterKind::Relational {
            call: authorize,
            relation: equal_decision,
            why: "Model operation strings map to supported Rust operation variants; aliases that collapse distinct strings are outside the adapter domain.",
        }
    ),
    entry!(
        "verifyPageTokenScope",
        AdapterKind::Relational {
            call: page_scope,
            relation: equal_decision,
            why: "Shift both model timestamps together to represent the modeled expiration using the codec's fixed 900-second TTL; compare the decode decision.",
        }
    ),
    direct!("validS3ObjectKey", valid_key),
    direct!("validAnydocLimits", limits),
    direct!("parseFormat", format),
    direct!("formatFromExtension", format),
    direct!("resolveFormat", resolve),
    direct!("truncatedLen", truncated),
];
fn same_acceptance(_: &Value, model: &Value, actual: &Value) -> bool {
    model.get("ok").is_some() == actual.as_bool().unwrap_or(false)
}

fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    field(v, k)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}

fn root_walk(v: &Value) -> Result<Value, AdapterError> {
    use std::os::unix::fs::symlink;
    keys(v, &["w"])?;
    let w = field(v, "w")?;
    keys(
        w,
        &[
            "rootAncestorSymlink",
            "rootComps",
            "relPath",
            "encounteredSymlink",
        ],
    )?;
    let bytes = field(w, "relPath")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("relPath".into()))?
        .iter()
        .map(|x| {
            crate::canon::decode_u64(x)
                .ok()
                .and_then(|n| u8::try_from(n).ok())
                .ok_or_else(|| AdapterError::Decode("relPath byte".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let rel = std::str::from_utf8(&bytes)
        .map_err(|_| AdapterError::Domain("UTF-8 fixture path".into()))?;
    if !["a", "", "../a"].contains(&rel) {
        return Err(AdapterError::Domain("fixture path".into()));
    }
    let tmp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = tmp.path().join("root");
    std::fs::create_dir(&root).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let outside = tmp.path().join("outside");
    std::fs::write(&outside, b"outside").map_err(|e| AdapterError::Rust(e.to_string()))?;
    if boolean(w, "encounteredSymlink")? {
        symlink(&outside, root.join("a")).map_err(|e| AdapterError::Rust(e.to_string()))?;
    } else {
        std::fs::write(root.join("a"), b"ok").map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let selected = if boolean(w, "rootAncestorSymlink")? {
        let link = tmp.path().join("link");
        symlink(&root, &link).map_err(|e| AdapterError::Rust(e.to_string()))?;
        link
    } else {
        root
    };
    let result = anydoc::SafeRootReader::open_root(&selected, &())
        .and_then(|reader| reader.read_bounded(rel, 16, &()));
    Ok(json!(result.is_ok()))
}

struct GrowFile {
    path: std::path::PathBuf,
    extra: usize,
}
impl anydoc::AnydocRaceHooks for GrowFile {
    fn after_leaf_stat_before_read(&self, _: &str, _: u64) {
        use std::io::Write;
        if let Ok(mut file) = std::fs::OpenOptions::new().append(true).open(&self.path) {
            let _ = file.write_all(&vec![b'x'; self.extra]);
        }
    }
}

fn bounded_read(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["w"])?;
    let w = field(v, "w")?;
    keys(
        w,
        &[
            "isRegularFile",
            "isSpecialOrFifo",
            "statSize",
            "streamBytes",
            "maxInputBytes",
            "docCount",
            "maxDocuments",
        ],
    )?;
    let stat = natural(w, "statSize")?;
    let stream = natural(w, "streamBytes")?;
    let max = natural(w, "maxInputBytes")?;
    if stat > 4096
        || stream > 4096
        || stream < stat
        || natural(w, "docCount")? > natural(w, "maxDocuments")?
        || natural(w, "maxDocuments")? > 50
    {
        return Err(AdapterError::Domain(
            "bounded filesystem fixture and caller document policy".into(),
        ));
    }
    let tmp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = tmp.path().join("a");
    let _socket = if boolean(w, "isSpecialOrFifo")? {
        Some(
            std::os::unix::net::UnixListener::bind(&path)
                .map_err(|e| AdapterError::Rust(e.to_string()))?,
        )
    } else {
        if !boolean(w, "isRegularFile")? {
            std::fs::create_dir(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
        } else {
            std::fs::write(&path, vec![b'x'; stat as usize])
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
        }
        None
    };
    let hooks = GrowFile {
        path,
        extra: (stream - stat) as usize,
    };
    let result = anydoc::SafeRootReader::open_root(tmp.path(), &())
        .and_then(|reader| reader.read_bounded("a", max, &hooks));
    Ok(json!(result.is_ok()))
}

fn equal_decision(_: &Value, model: &Value, actual: &Value) -> bool {
    model == actual
}

fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn keys(v: &Value, k: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, k)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    field(v, k)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn natural(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(field(v, k)?).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn tag(k: &str) -> Value {
    json!({"kind":k,"fields":{}})
}
fn variant(v: &Value) -> Result<&str, AdapterError> {
    keys(v, &["kind", "fields"])?;
    keys(field(v, "fields")?, &[])?;
    string(v, "kind")
}
fn optional_str<'a>(v: &'a Value, k: &str) -> Result<Option<&'a str>, AdapterError> {
    match field(v, k)? {
        Value::Null => Ok(None),
        Value::String(s) => Ok(Some(s)),
        _ => Err(AdapterError::Decode(k.into())),
    }
}
fn encode_format(f: Option<Format>) -> Value {
    match f {
        None => Value::Null,
        Some(f) => tag(match f {
            Format::Doc => "doc",
            Format::Docx => "docx",
            Format::Odt => "odt",
            Format::Pdf => "pdf",
            Format::Ppt => "ppt",
            Format::Pptx => "pptx",
            Format::Rtf => "rtf",
            Format::Epub => "epub",
            Format::Excel => "excel",
            Format::Ods => "ods",
            Format::Odp => "odp",
            Format::Csv => "csv",
        }),
    }
}
fn decode_format(v: &Value) -> Result<Option<Format>, AdapterError> {
    if v.is_null() {
        return Ok(None);
    };
    let k = variant(v)?;
    let f =
        anydoc::format_from_extension(k).ok_or_else(|| AdapterError::Decode("format".into()))?;
    if encode_format(Some(f)) != *v {
        return Err(AdapterError::Decode("format".into()));
    }
    Ok(Some(f))
}
fn format(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["s"])?;
    let s = string(v, "s")?;
    if !s.is_ascii() {
        return Err(AdapterError::Domain("ASCII extensions".into()));
    }
    Ok(encode_format(anydoc::format_from_extension(s)))
}
fn resolve(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["explicit", "content", "ext"])?;
    Ok(encode_format(anydoc::resolve_format(
        decode_format(field(v, "explicit")?)?,
        decode_format(field(v, "content")?)?,
        decode_format(field(v, "ext")?)?,
    )))
}
fn select(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["mode", "operatorBin", "workflowOverride"])?;
    let mode = match variant(field(v, "mode")?)? {
        "workflowPlugin" => ExecMode::WorkflowPlugin,
        "standaloneCli" => ExecMode::StandaloneCli,
        _ => return Err(AdapterError::Decode("mode".into())),
    };
    let result = anydoc::select_converter(
        mode,
        optional_str(v, "operatorBin")?,
        optional_str(v, "workflowOverride")?,
    );
    Ok(match result {
        Ok(ConverterSelection::Native) => json!({"ok":tag("native")}),
        Ok(ConverterSelection::OperatorBin(b)) => {
            json!({"ok":{"kind":"operatorBin","fields":{"bin":b}}})
        }
        Ok(ConverterSelection::StandaloneBin(b)) => {
            json!({"ok":{"kind":"standaloneBin","fields":{"bin":b}}})
        }
        Err(_) => json!({"error":tag("policyBlocked")}),
    })
}
fn verify(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["i"])?;
    let i = field(v, "i")?;
    keys(
        i,
        &[
            "skewAbsSecs",
            "presignedTtlSecs",
            "region",
            "acceptedRegions",
            "payload",
        ],
    )?;
    let ttl = match field(i, "presignedTtlSecs")? {
        Value::Null => None,
        x => Some(crate::canon::decode_u64(x).map_err(|e| AdapterError::Decode(e.to_string()))?),
    };
    let regions: Vec<String> = serde_json::from_value(field(i, "acceptedRegions")?.clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let payload = match variant(field(i, "payload")?)? {
        "unsignedPayload" => PayloadPolicy::UnsignedPayload,
        "sha256Hex64" => PayloadPolicy::Sha256Hex64("0".repeat(64)),
        "streaming" => PayloadPolicy::Streaming,
        "other" => PayloadPolicy::Other(String::new()),
        _ => return Err(AdapterError::Decode("payload".into())),
    };
    Ok(json!(
        sigv4::verify_sigv4_policy(
            natural(i, "skewAbsSecs")?,
            ttl,
            string(i, "region")?,
            &regions,
            &payload
        )
        .is_ok()
    ))
}
fn operation(value: &str) -> Result<noko_plugin_s3_core::Operation, AdapterError> {
    use noko_plugin_s3_core::Operation;
    match value {
        "listBuckets" => Ok(Operation::ListBuckets),
        "headBucket" => Ok(Operation::HeadBucket),
        "listObjectsV2" | "list" => Ok(Operation::ListObjectsV2),
        "headObject" => Ok(Operation::HeadObject),
        "getObject" | "get" => Ok(Operation::GetObject),
        "putObject" | "put" => Ok(Operation::PutObject),
        "deleteObject" | "delete" => Ok(Operation::DeleteObject),
        _ => Err(AdapterError::Domain("supported S3 operation".into())),
    }
}

fn authorize(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_authz::{AuthorizationPolicy, Grant};
    keys(v, &["grants", "principal", "op", "bucket", "key"])?;
    let op = string(v, "op")?;
    let request_op = operation(op)?;
    let mut grants = Vec::new();
    for grant in field(v, "grants")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("grants".into()))?
    {
        keys(grant, &["principal", "op", "bucket", "keyPrefix"])?;
        let grant_op = string(grant, "op")?;
        // The model compares operation strings; avoid aliases collapsing distinct strings.
        if grant_op != op && operation(grant_op)? == request_op {
            return Err(AdapterError::Domain("distinct operation aliases".into()));
        }
        grants.push(Grant {
            principal: string(grant, "principal")?.into(),
            operation: operation(grant_op)?,
            bucket: string(grant, "bucket")?.into(),
            key_prefix: Some(string(grant, "keyPrefix")?.into()),
        });
    }
    let policy =
        AuthorizationPolicy::new(grants).map_err(|e| AdapterError::Domain(e.to_string()))?;
    Ok(json!(policy.authorize(
        string(v, "principal")?,
        request_op,
        string(v, "bucket")?,
        Some(string(v, "key")?)
    )))
}

fn scope(v: &Value) -> Result<(noko_plugin_s3_pagetoken::PageTokenScope, i64), AdapterError> {
    keys(
        v,
        &[
            "backend",
            "principal",
            "op",
            "bucket",
            "grantPrefix",
            "requestedPrefix",
            "delimiter",
            "expiresAt",
        ],
    )?;
    let expiry = string(v, "expiresAt")?
        .parse()
        .map_err(|_| AdapterError::Decode("expiresAt".into()))?;
    Ok((
        noko_plugin_s3_pagetoken::PageTokenScope {
            backend: string(v, "backend")?.into(),
            principal: string(v, "principal")?.into(),
            operation: string(v, "op")?.into(),
            bucket: string(v, "bucket")?.into(),
            grant_prefix: string(v, "grantPrefix")?.into(),
            requested_prefix: string(v, "requestedPrefix")?.into(),
            delimiter: string(v, "delimiter")?.into(),
        },
        expiry,
    ))
}

fn page_scope(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::PaginationKeyRing;
    use noko_plugin_s3_pagetoken::PageTokenCodec;
    keys(v, &["e", "a", "now"])?;
    let (expected, _) = scope(field(v, "e")?)?;
    let (actual, expiry) = scope(field(v, "a")?)?;
    let now: i64 = string(v, "now")?
        .parse()
        .map_err(|_| AdapterError::Decode("now".into()))?;
    // Shift the modeled timestamps together so the real codec's fixed TTL can represent them.
    let shift = 900_i128 + (-i128::from(expiry).min(i128::from(now))).max(0);
    let encode_at = u64::try_from(i128::from(expiry) + shift - 900)
        .map_err(|_| AdapterError::Domain("timestamp range".into()))?;
    let decode_at = u64::try_from(i128::from(now) + shift)
        .map_err(|_| AdapterError::Domain("timestamp range".into()))?;
    let ring = PaginationKeyRing {
        active_key_id: "test".into(),
        keys: [("test".into(), [7; 32].into())].into_iter().collect(),
    };
    let codec = PageTokenCodec::new(ring).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let token = codec
        .encode(&actual, "cursor", encode_at)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    Ok(json!(codec.decode(&token, &expected, decode_at).is_ok()))
}

fn limits(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["l"])?;
    let l = field(v, "l")?;
    keys(l, &["maxInputBytes", "maxMarkdownBytes", "maxDocuments"])?;
    let cv = |k| usize::try_from(natural(l, k)?).map_err(|_| AdapterError::Domain(k.into()));
    Ok(json!(
        anydoc::Limits {
            max_input_bytes: cv("maxInputBytes")?,
            max_markdown_bytes: cv("maxMarkdownBytes")?,
            max_documents: cv("maxDocuments")?
        }
        .validate()
        .is_ok()
    ))
}

fn valid_key(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["k"])?;
    let bytes = field(v, "k")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("k".into()))?
        .iter()
        .map(|x| {
            let n = crate::canon::decode_u64(x).map_err(|e| AdapterError::Decode(e.to_string()))?;
            u8::try_from(n).map_err(|_| AdapterError::Decode("byte".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let text =
        std::str::from_utf8(&bytes).map_err(|_| AdapterError::Domain("UTF-8 paths".into()))?;
    Ok(json!(noko_plugin_s3_core::ObjectKey::parse(text).is_ok()))
}
fn truncated(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["rawLen", "maxBytes"])?;
    let raw = usize::try_from(natural(v, "rawLen")?)
        .map_err(|_| AdapterError::Domain("rawLen".into()))?;
    let max = usize::try_from(natural(v, "maxBytes")?)
        .map_err(|_| AdapterError::Domain("maxBytes".into()))?;
    if raw > 4096 {
        return Err(AdapterError::Domain("bounded ASCII fixture".into()));
    }
    Ok(json!(
        anydoc::truncate_markdown(&"x".repeat(raw), max)
            .len()
            .to_string()
    ))
}

#[cfg(test)]
mod tests {
    #[test]
    fn object_key_length_boundary() {
        use serde_json::json;
        let valid = "a/".repeat(511) + "aa";
        assert_eq!(valid.len(), 1024);
        let input = |value: &str| json!({"k": value.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>()});
        assert_eq!(super::valid_key(&input(&valid)), Ok(json!(true)));
        let oversized = valid + "a";
        assert!(noko_plugin_s3_core::ObjectKey::parse(&oversized).is_err());
        assert_eq!(super::valid_key(&input(&oversized)), Ok(json!(false)));
    }
    #[test]
    fn replay_s3_anydoc_policy() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.S3AnydocPolicy.jsonl");
        crate::vectors::replay_vectors(&path).expect("S3AnydocPolicy vectors must replay");
    }
}
