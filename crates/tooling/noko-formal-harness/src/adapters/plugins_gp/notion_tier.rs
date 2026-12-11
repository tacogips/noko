use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_httpx::Outcome;
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Productivity.NotionTier";
macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! hook {
    ($name:literal, $crate_name:literal, $item:literal, $why:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: $crate_name,
                item: $item,
                why: $why,
            }),
        }
    };
}
macro_rules! helper {
    ($name:literal, $covered:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Exempt(Exemption::ModelHelper {
                covered_by: $covered,
            }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    direct!("maxUploadBytes", max_upload),
    direct!("notionLinkedCrates", notion_linked_crates),
    AdapterEntry {
        module: MODULE,
        function: "notionAllows",
        kind: AdapterKind::Relational {
            call: notion_allows,
            relation: same_tier_decision,
            why: "Model operation categories map to representative catalog operations with the same role policy",
        },
    },
    helper!("isRetryableNotionRejection", "classifyNotionFailure"),
    direct!("classifyNotionFailure", classify),
    direct!("publishPagePartialDisposition", partial_disposition),
    AdapterEntry {
        module: MODULE,
        function: "validPublishChunk",
        kind: AdapterKind::Relational {
            call: valid_publish_chunk,
            relation: same_tier_decision,
            why: "Three synthetic requests exercise the independent block count, descendant count, and serialized byte limits.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "isPathPrefix",
        kind: AdapterKind::Relational {
            call: is_path_prefix,
            relation: same_tier_decision,
            why: "A synthetic directory hierarchy checks a single root using ConfinedRoots::from_env.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "inAnyRoot",
        kind: AdapterKind::Relational {
            call: in_any_root,
            relation: same_tier_decision,
            why: "Synthetic directories translate path segments into canonical roots and use ConfinedRoots::from_env to check containment.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "resolveUploadPath",
        kind: AdapterKind::Relational {
            call: resolve_upload_path,
            relation: same_tier_decision,
            why: "Distinct tempdir file contents reveal whether ConfinedRoots::read resolves the fixture relative to the workflow directory or as an absolute path.",
        },
    },
    hook!(
        "hostAuthorizedRoots",
        "noko-plugin-notion-write",
        "confined_roots::ConfinedRoots::from_env",
        "host root construction requires the write crate"
    ),
    hook!(
        "effectiveUploadRoots",
        "noko-plugin-notion-write",
        "confined_roots::ConfinedRoots::from_env",
        "filesystem confinement requires the write crate"
    ),
    AdapterEntry {
        module: MODULE,
        function: "checkConfinedUploadPath",
        kind: AdapterKind::Relational {
            call: check_confined_upload_path,
            relation: same_tier_decision,
            why: "Canonical model paths map to isolated directories, files and filesystem aliases; the production policy constructs roots and reads targets.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "safeFilename",
        kind: AdapterKind::KnownDivergence {
            call: filename,
            relation: filename_difference,
            finding: "P9-DIV-GP-B-01: Rust also rejects quotes and filenames longer than 200 bytes",
            applies: filename_applies,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "trustedFileUrl",
        kind: AdapterKind::KnownDivergence {
            call: trusted,
            relation: trusted_difference,
            finding: "P9-DIV-GP-B-02: Rust enforces provider-owned buckets and safe paths instead of a caller supplied host list; the adapter uses /file and does not exercise the alternate S3 path form",
            applies: trusted_applies,
        },
    },
    direct!("validRetryAfter", retry_after),
    AdapterEntry {
        module: MODULE,
        function: "validatePagePath",
        kind: AdapterKind::Relational {
            call: validate_page_path,
            relation: same_tier_decision,
            why: "An injected page fetcher connects ensure_page_path to the production child-page scanner and its 100-page limit.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "isLoopbackHost",
        kind: AdapterKind::Relational {
            call: loopback_host,
            relation: same_tier_decision,
            why: "A complete synthetic request projects production host validation; the adapter restricts hosts to ordinary lowercase names and numeric ports.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "checkLoopbackRequest",
        kind: AdapterKind::Relational {
            call: check_loopback,
            relation: same_tier_decision,
            why: "Synthetic POST requests with a valid content length exercise host, origin, and bearer validation; other framing and methods have differing rejection precedence.",
        },
    },
];
fn keys(args: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(args, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn string<'a>(args: &'a Value, name: &str) -> Result<&'a str, AdapterError> {
    args.get(name)
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode(name.into()))
}
fn max_upload(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &[])?;
    Ok(json!(
        noko_plugin_notion_core::MAX_TRANSFER_BYTES.to_string()
    ))
}
fn notion_linked_crates(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["a"])?;
    let role = &args["a"];
    keys(role, &["kind", "fields"])?;
    keys(&role["fields"], &[])?;
    let tier = string(role, "kind")?;
    if !["reader", "writer"].contains(&tier) {
        return Err(AdapterError::Decode("role".into()));
    }
    static GRAPH: std::sync::OnceLock<Result<noko_archtest::metadata::WorkspaceGraph, String>> =
        std::sync::OnceLock::new();
    let graph = GRAPH
        .get_or_init(|| {
            let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
            noko_archtest::metadata::WorkspaceGraph::load(&root).map_err(|e| e.to_string())
        })
        .as_ref()
        .map_err(|e| AdapterError::Rust(e.clone()))?;
    let binary = format!("noko-notion-{tier}");
    let package = graph
        .packages
        .iter()
        .find(|p| p.name == binary)
        .ok_or_else(|| AdapterError::Rust(format!("missing package {binary}")))?;
    Ok(Value::Array(
        ["core", "read", "write", "cli"]
            .into_iter()
            .filter(|name| {
                package
                    .dependencies
                    .iter()
                    .any(|dep| dep == &format!("noko-plugin-notion-{name}"))
            })
            .map(|kind| json!({"kind": kind, "fields": {}}))
            .collect(),
    ))
}
fn notion_allows(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["role", "a"])?;
    let role = &args["role"];
    keys(role, &["kind", "fields"])?;
    keys(&role["fields"], &[])?;
    let role = match string(role, "kind")? {
        "reader" => noko_plugin_notion_core::NotionRole::Reader,
        "writer" => noko_plugin_notion_core::NotionRole::Writer,
        _ => return Err(AdapterError::Decode("role".into())),
    };
    let op = &args["a"];
    keys(op, &["kind", "fields"])?;
    let name = match string(op, "kind")? {
        "queryOp" => {
            keys(&op["fields"], &[])?;
            "page"
        }
        "mutationOp" => {
            keys(&op["fields"], &["destructive"])?;
            if op["fields"]["destructive"]
                .as_bool()
                .ok_or_else(|| AdapterError::Decode("destructive".into()))?
            {
                "archivePage"
            } else {
                "updatePage"
            }
        }
        "publishPage" => {
            keys(&op["fields"], &[])?;
            "ensurePagePath"
        }
        "uploadLocalFile" => {
            keys(&op["fields"], &[])?;
            "sendFileUpload"
        }
        _ => return Err(AdapterError::Decode("a".into())),
    };
    Ok(json!(noko_plugin_notion_core::catalog::allowed(role, name)))
}
fn same_tier_decision(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}

fn resolve_upload_path(args: &Value) -> Result<Value, AdapterError> {
    keys(
        args,
        &["workflowWorkingDir", "pluginCwd", "isAbsolute", "target"],
    )?;
    let work_name = args["workflowWorkingDir"]
        .as_array()
        .filter(|path| path.len() == 1)
        .and_then(|path| path[0].as_str())
        .filter(|name| ["work", "home"].contains(name))
        .ok_or_else(|| AdapterError::Domain("unsupported synthetic working directory".into()))?;
    if args["target"] != json!(["file"]) {
        return Err(AdapterError::Domain("unsupported synthetic path".into()));
    }
    if !args["pluginCwd"].is_array() {
        return Err(AdapterError::Decode("pluginCwd".into()));
    }
    let absolute = args["isAbsolute"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isAbsolute".into()))?;
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let work = dir.path().join(work_name);
    std::fs::create_dir(&work).map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::write(dir.path().join("file"), b"[\"file\"]")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::write(work.join("file"), json!([work_name, "file"]).to_string())
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_WORKFLOW_WORKING_DIR".into(),
        work.to_string_lossy().into_owned(),
    );
    env.insert(
        "NOKO_PLUGIN_ALLOWED_READ_ROOTS".into(),
        dir.path().to_string_lossy().into_owned(),
    );
    let policy = noko_plugin_notion_write::confined_roots::ConfinedRoots::from_env(
        &env,
        &[dir.path().to_owned()],
    )
    .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = if absolute {
        dir.path().join("file")
    } else {
        std::path::PathBuf::from("file")
    };
    let data = policy
        .read(&path)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    serde_json::from_slice(&data).map_err(|e| AdapterError::Rust(e.to_string()))
}
fn validate_page_path(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["titles", "scanPages"])?;
    let pages = crate::canon::decode_u64(&args["scanPages"])
        .map_err(|_| AdapterError::Decode("scanPages".into()))?;
    let titles = args["titles"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("titles".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("title".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|err| AdapterError::Rust(err.to_string()))?;
    const PAGE_ID: &str = "00000000-0000-4000-8000-000000000000";
    Ok(json!(
        noko_plugin_notion_write::page_path::ensure_page_path::<()>(
            PAGE_ID,
            &titles,
            &[],
            |parent, title| {
                let mut fetched = 0_u64;
                runtime
                    .block_on(noko_plugin_notion_read::resolvers::find_child_page(
                        parent,
                        title,
                        |_, _| {
                            fetched += 1;
                            let more = fetched < pages;
                            async move {
                                Ok(json!({"results": [], "has_more": more, "next_cursor": "next"}))
                            }
                        },
                    ))
                    .map(|_| None)
                    .map_err(|_| ())
            },
            |_, _, _| Ok(PAGE_ID.to_owned())
        )
        .is_ok()
    ))
}
fn classify(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["isMutation", "httpxOutcome", "status", "code"])?;
    args["isMutation"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isMutation".into()))?;
    let outcome = if args["httpxOutcome"].is_null() {
        None
    } else {
        let v = &args["httpxOutcome"];
        keys(v, &["kind", "fields"])?;
        keys(&v["fields"], &[])?;
        Some(match string(v, "kind")? {
            "notDispatched" => Outcome::NotDispatched,
            "rejected" => Outcome::Rejected,
            "unknown" => Outcome::Unknown,
            _ => return Err(AdapterError::Decode("httpxOutcome".into())),
        })
    };
    let status = if args["status"].is_null() {
        None
    } else {
        Some(
            u16::try_from(
                crate::canon::decode_u64(&args["status"])
                    .map_err(|_| AdapterError::Decode("status".into()))?,
            )
            .map_err(|_| AdapterError::Domain("status".into()))?,
        )
    };
    let code = if args["code"].is_null() {
        None
    } else {
        Some(string(args, "code")?)
    };
    let result = noko_plugin_notion_core::classify_notion_failure(outcome, status, code);
    let outcome = match result.outcome {
        Outcome::NotDispatched => "notDispatched",
        Outcome::Rejected => "rejected",
        Outcome::Unknown => "unknown",
    };
    Ok(json!({"outcome":{"kind":outcome,"fields":{}}, "retryable":result.retryable}))
}
fn filename(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["s"])?;
    Ok(json!(noko_plugin_notion_core::safe_filename(string(
        args, "s"
    )?)))
}
fn filename_applies(args: &Value) -> bool {
    args["s"].as_str().is_some_and(|s| {
        !s.is_empty()
            && s.chars()
                .all(|c| c != '/' && c != '\\' && !c.is_ascii_control())
            && (s.contains('"') || s.len() > 200)
    })
}
fn filename_difference(args: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
        || (actual == &json!(false)
            && expected == &json!(true)
            && args["s"]
                .as_str()
                .is_some_and(|s| s.contains('"') || s.len() > 200))
}
fn trusted(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["scheme", "host", "allowedHosts"])?;
    let scheme = string(args, "scheme")?;
    let host = string(args, "host")?;
    args["allowedHosts"]
        .as_array()
        .filter(|a| a.iter().all(Value::is_string))
        .ok_or_else(|| AdapterError::Decode("allowedHosts".into()))?;
    if !host
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
    {
        return Err(AdapterError::Domain("host".into()));
    }
    Ok(json!(noko_plugin_notion_core::transfer::trusted_file_url(
        &format!("{scheme}://{host}/file")
    )))
}
fn trusted_applies(args: &Value) -> bool {
    let Some(host) = args["host"].as_str() else {
        return false;
    };
    let Some(hosts) = args["allowedHosts"].as_array() else {
        return false;
    };
    let allowed = hosts.iter().any(|h| h.as_str() == Some(host));
    let provider = host == "prod-files-secure.s3.us-west-2.amazonaws.com";
    args["scheme"] == "https" && provider != allowed
}
fn trusted_difference(args: &Value, actual: &Value, expected: &Value) -> bool {
    if actual == expected {
        return true;
    }
    let host = args["host"].as_str().unwrap_or("");
    let allowed = args["allowedHosts"]
        .as_array()
        .is_some_and(|hosts| hosts.iter().any(|h| h.as_str() == Some(host)));
    let provider = host == "prod-files-secure.s3.us-west-2.amazonaws.com";
    args["scheme"] == "https" && actual == &json!(provider) && expected == &json!(allowed)
}
fn retry_after(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["sec"])?;
    let sec =
        crate::canon::decode_u64(&args["sec"]).map_err(|_| AdapterError::Decode("sec".into()))?;
    Ok(json!(
        noko_plugin_notion_core::retry_after_seconds(&sec.to_string()).is_some()
    ))
}

fn partial_disposition(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["nonIdempotentSucceeded", "base"])?;
    let succeeded = args["nonIdempotentSucceeded"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("nonIdempotentSucceeded".into()))?;
    let base = &args["base"];
    keys(base, &["retryable", "retryAfter", "outcome"])?;
    let retryable = base["retryable"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("retryable".into()))?;
    let retry_after = if base["retryAfter"].is_null() {
        None
    } else {
        Some(
            crate::canon::decode_u64(&base["retryAfter"])
                .map_err(|_| AdapterError::Decode("retryAfter".into()))?,
        )
    };
    keys(&base["outcome"], &["kind", "fields"])?;
    keys(&base["outcome"]["fields"], &[])?;
    let outcome = match string(&base["outcome"], "kind")? {
        "notDispatched" => Outcome::NotDispatched,
        "rejected" => Outcome::Rejected,
        "unknown" => Outcome::Unknown,
        _ => return Err(AdapterError::Decode("outcome".into())),
    };
    let result = noko_plugin_notion_write::legacy::publish_failure(
        "synthetic",
        &serde_json::Map::new(),
        "synthetic",
        succeeded,
        retryable,
        retry_after,
        outcome,
    );
    let outcome = match result.effect_outcome {
        Outcome::NotDispatched => "notDispatched",
        Outcome::Rejected => "rejected",
        Outcome::Unknown => "unknown",
    };
    Ok(
        json!({"retryable":result.is_retryable,"retryAfter":result.retry_after.map(|n| n.to_string()),"outcome":{"kind":outcome,"fields":{}}}),
    )
}

fn loopback_host(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["h"])?;
    let host = string(args, "h")?;
    let (hostname, port) = host
        .rsplit_once(':')
        .ok_or_else(|| AdapterError::Domain("host port".into()))?;
    port.parse::<u16>()
        .map_err(|_| AdapterError::Domain("host port".into()))?;
    if hostname.is_empty()
        || !hostname
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'.' || c == b'-')
    {
        return Err(AdapterError::Domain("hostname".into()));
    }
    let head = format!("POST /graphql HTTP/1.1\r\nHost: {host}\r\nContent-Length: 0\r\n\r\n");
    Ok(json!(
        noko_plugin_notion_cli::validate_head(head.as_bytes(), None).is_ok()
    ))
}

fn check_loopback(args: &Value) -> Result<Value, AdapterError> {
    let r = &args["r"];
    let boolean = |name: &str| {
        r[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let field = |name: &str| {
        r[name]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let host = field("host")?;
    if field("method")? != "POST"
        || field("path")? != "/graphql"
        || boolean("hasTransferEncoding")?
        || !boolean("hasContentLength")?
        || !host.bytes().all(|c| {
            c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'.' || c == b':' || c == b'-'
        })
        || host
            .rsplit_once(':')
            .and_then(|(_, p)| p.parse::<u16>().ok())
            .is_none()
    {
        return Err(AdapterError::Domain("unsupported request framing".into()));
    }
    let optional = |name: &str| -> Result<Option<&str>, AdapterError> {
        if r[name].is_null() {
            Ok(None)
        } else {
            field(name).map(Some)
        }
    };
    let token = optional("expectedToken")?;
    let auth = optional("authHeader")?;
    if token
        .into_iter()
        .chain(auth)
        .any(|s| s.contains(['\r', '\n']))
    {
        return Err(AdapterError::Domain("header injection".into()));
    }
    let validate = |origin: Option<&str>| {
        let mut head = format!("POST /graphql HTTP/1.1\r\nHost: {host}\r\nContent-Length: 0\r\n");
        if let Some(value) = origin {
            head.push_str(&format!("Origin: {value}\r\n"));
        }
        if let Some(value) = auth {
            head.push_str(&format!("Authorization: {value}\r\n"));
        }
        head.push_str("\r\n");
        noko_plugin_notion_cli::validate_head(head.as_bytes(), token)
    };
    let response = if boolean("hasOrigin")? {
        let null = validate(Some("null"));
        if null != validate(Some("http://localhost.evil:80")) {
            return Err(AdapterError::Rust("hostile Origin results differ".into()));
        }
        null
    } else {
        validate(None)
    };
    let kind = match response {
        Ok(_) => "allow",
        Err(400) => "reject400",
        Err(401) => "reject401",
        Err(403) => "reject403",
        Err(_) => return Err(AdapterError::Domain("unmodeled status".into())),
    };
    Ok(json!({"kind":kind,"fields":{}}))
}

fn valid_publish_chunk(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["topBlocks", "totalNestedBlocks", "utf8Bytes"])?;
    let count = |name: &str, cap: u64| -> Result<usize, AdapterError> {
        let value =
            crate::canon::decode_u64(&args[name]).map_err(|_| AdapterError::Decode(name.into()))?;
        usize::try_from(value.min(cap)).map_err(|_| AdapterError::Domain(name.into()))
    };
    let top = count("topBlocks", 101)?;
    let nested = count("totalNestedBlocks", 901)?;
    let bytes = count("utf8Bytes", 399_489)?;
    let chunk = noko_plugin_notion_write::chunking::notion_block_chunks;
    let top_ok = chunk(vec![json!(null); top]).is_ok_and(|parts| parts.len() <= 1);
    let parent = json!({"type":"paragraph", "paragraph":{"children":vec![json!(null); nested]}});
    let nested_ok = chunk(vec![parent]).is_ok_and(|parts| parts.len() == 1);
    // A one-element array containing a plain ASCII string has four bytes of JSON overhead.
    let byte_fixture = if bytes < 4 {
        Vec::new()
    } else {
        vec![json!("a".repeat(bytes - 4))]
    };
    let bytes_ok = chunk(byte_fixture).is_ok_and(|parts| parts.len() <= 1);
    Ok(json!(top_ok && nested_ok && bytes_ok))
}

fn check_confined_upload_path(args: &Value) -> Result<Value, AdapterError> {
    keys(
        args,
        &[
            "hostRoots",
            "baseRoots",
            "requestedRoots",
            "targetPath",
            "isRegularFile",
            "sizeBytes",
        ],
    )?;
    let host = &args["hostRoots"];
    let base = &args["baseRoots"];
    let requested = &args["requestedRoots"];
    let target = &args["targetPath"];
    let home_case = *host == json!([["home"]]) && *base == json!([["home"]]);
    if !home_case && (*host != json!([["work"], ["allowed"]]) || *base != json!([["work"]])) {
        return Err(AdapterError::Domain("fixture roots".into()));
    }
    if *requested != json!([])
        && *requested != json!([["allowed"]])
        && *requested != json!([["outside"]])
    {
        return Err(AdapterError::Domain("fixture requested roots".into()));
    }
    let roots = requested
        .as_array()
        .ok_or_else(|| AdapterError::Decode("requestedRoots".into()))?;
    if roots.iter().any(|root| {
        *root != json!(["work"]) && *root != json!(["allowed"]) && *root != json!(["outside"])
    }) {
        return Err(AdapterError::Domain("requested root".into()));
    }
    let root = target
        .as_array()
        .filter(|p| p.len() == 2 && p[1] == "file")
        .and_then(|p| p[0].as_str())
        .filter(|p| ["work", "allowed", "outside", "home"].contains(p))
        .ok_or_else(|| AdapterError::Domain("target path".into()))?;
    let regular = args["isRegularFile"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isRegularFile".into()))?;
    let size = crate::canon::decode_u64(&args["sizeBytes"])
        .map_err(|_| AdapterError::Decode("sizeBytes".into()))?;
    if home_case && (*requested != json!([]) || root != "home" || !regular || size > 1)
        || !home_case && root == "home"
    {
        return Err(AdapterError::Domain("home fixture".into()));
    }
    if (!regular && size != 0) || ![0, 1, 20 * 1024 * 1024 + 1].contains(&size) {
        return Err(AdapterError::Domain("fixture size".into()));
    }
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    for name in ["work", "allowed", "outside"] {
        std::fs::create_dir(dir.path().join(name))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let path = dir
        .path()
        .join(if home_case { "work" } else { root })
        .join("file");
    if regular {
        let file = std::fs::File::create(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
        file.set_len(size)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    } else {
        std::fs::create_dir(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_WORKFLOW_WORKING_DIR".into(),
        dir.path().join("work").to_string_lossy().into_owned(),
    );
    if !home_case {
        env.insert(
            "NOKO_PLUGIN_ALLOWED_READ_ROOTS".into(),
            dir.path().join("allowed").to_string_lossy().into_owned(),
        );
    }
    let requested_paths = roots
        .iter()
        .map(|item| dir.path().join(item[0].as_str().unwrap_or_default()))
        .collect::<Vec<_>>();
    let policy =
        noko_plugin_notion_write::confined_roots::ConfinedRoots::from_env(&env, &requested_paths);
    let accepted = policy
        .as_ref()
        .is_ok_and(|policy| policy.read(&path).is_ok());
    if root == "outside" && regular && size == 1 && roots.is_empty() {
        let policy = policy.map_err(|e| AdapterError::Rust(e.to_string()))?;
        let traversal = dir
            .path()
            .join("work")
            .join("..")
            .join("outside")
            .join("file");
        if policy.read(&traversal).is_ok() {
            return Err(AdapterError::Rust("traversal escaped root".into()));
        }
        #[cfg(unix)]
        {
            let link = dir.path().join("work").join("escape");
            std::os::unix::fs::symlink(&path, &link)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            if policy.read(&link).is_ok() {
                return Err(AdapterError::Rust("symlink escaped root".into()));
            }
        }
    }
    Ok(json!(accepted))
}

fn in_any_root(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["roots", "p"])?;
    let path = |v: &Value| -> Result<std::path::PathBuf, AdapterError> {
        let segments = v
            .as_array()
            .ok_or_else(|| AdapterError::Decode("path".into()))?;
        let mut result = std::path::PathBuf::new();
        for segment in segments {
            let segment = segment
                .as_str()
                .ok_or_else(|| AdapterError::Decode("segment".into()))?;
            if segment.is_empty() || !segment.bytes().all(|b| b.is_ascii_alphanumeric()) {
                return Err(AdapterError::Domain("path segment".into()));
            }
            result.push(segment);
        }
        Ok(result)
    };
    let roots = args["roots"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("roots".into()))?;
    let dir = tempfile::tempdir().map_err(|err| AdapterError::Rust(err.to_string()))?;
    let work = dir.path().join("work");
    let fs = dir.path().join("fs");
    std::fs::create_dir_all(&work).map_err(|err| AdapterError::Rust(err.to_string()))?;
    let candidate = fs.join(path(&args["p"])?);
    std::fs::create_dir_all(&candidate).map_err(|err| AdapterError::Rust(err.to_string()))?;
    let mut paths = Vec::new();
    for root in roots {
        let root = fs.join(path(root)?);
        std::fs::create_dir_all(&root).map_err(|err| AdapterError::Rust(err.to_string()))?;
        paths.push(root);
    }
    let joined =
        std::env::join_paths(paths).map_err(|err| AdapterError::Domain(err.to_string()))?;
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_WORKFLOW_WORKING_DIR".into(),
        work.to_string_lossy().into_owned(),
    );
    if !roots.is_empty() {
        env.insert(
            "NOKO_PLUGIN_ALLOWED_READ_ROOTS".into(),
            joined.to_string_lossy().into_owned(),
        );
    }
    Ok(json!(
        noko_plugin_notion_write::confined_roots::ConfinedRoots::from_env(&env, &[candidate])
            .is_ok()
    ))
}

fn is_path_prefix(args: &Value) -> Result<Value, AdapterError> {
    keys(args, &["a", "a_1"])?;
    in_any_root(&json!({"roots": [args["a"].clone()], "p": args["a_1"]}))
}
