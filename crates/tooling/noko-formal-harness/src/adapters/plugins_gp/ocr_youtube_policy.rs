use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "ocrLinkedCrates",
        kind: AdapterKind::Direct {
            call: ocr_linked_crates,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "classifyOcrMethod",
        kind: AdapterKind::Direct { call: classify },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "clientAllows",
        kind: AdapterKind::Direct {
            call: client_allows,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "ocrHostForLocation",
        kind: AdapterKind::Direct { call: host },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "canSpliceRawDocument",
        kind: AdapterKind::Direct { call: splice },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "ocrAllPagesStep",
        kind: AdapterKind::Direct {
            call: all_pages_step,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "ocrPollStep",
        kind: AdapterKind::Direct { call: poll_step },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "jwtClaimsValid",
        kind: AdapterKind::Direct { call: claims },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "ocrWriteFailureOutcome",
        kind: AdapterKind::Direct { call: failure },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "youtubeLinkedCrates",
        kind: AdapterKind::Direct {
            call: youtube_linked_crates,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "youtubePinnedExecutable",
        kind: AdapterKind::Direct {
            call: pinned_executable,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "youtubeScopeAllows",
        kind: AdapterKind::Direct { call: scope_allows },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "channelGuard",
        kind: AdapterKind::Direct { call: channel },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "validUploadSessionUrl",
        kind: AdapterKind::Direct { call: url },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "validVideoUpload",
        kind: AdapterKind::Direct { call: video },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "validCaptionUpload",
        kind: AdapterKind::Direct { call: caption },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "youtubeChunkFailureDecision",
        kind: AdapterKind::Direct {
            call: chunk_failure,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.OcrYoutubePolicy",
        function: "youtubeCredPrecedence",
        kind: AdapterKind::Relational {
            call: credential_source,
            relation: credential_source_relation,
            why: "The shared Google selector represents the saved-file input as its legacy source; YouTube CLI integration is not exercised",
        },
    },
];

fn string<'a>(a: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    a.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn boolean(a: &Value, key: &str) -> Result<bool, AdapterError> {
    a.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn nat(a: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(a.get(key).ok_or_else(|| AdapterError::Decode(key.into()))?)
        .map_err(|_| AdapterError::Decode(key.into()))
}
fn keys(a: &Value, keys: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(a, keys)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn classify(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["method", "isBatchDeleteDocuments", "isListDocuments"])?;
    let method = string(&a["method"], "kind")?;
    if !["get", "post", "patch", "put", "delete"].contains(&method) {
        return Err(AdapterError::Decode("method".into()));
    }
    let batch = boolean(a, "isBatchDeleteDocuments")?;
    let list = boolean(a, "isListDocuments")?;
    let id = if batch {
        "x.batchDeleteDocuments"
    } else if list {
        "x.listDocuments"
    } else {
        "x.other"
    };
    let cap = noko_plugin_gocr_core::classify(method, id);
    let kind = match cap {
        noko_plugin_gocr_core::OcrCapability::Reader => "reader",
        noko_plugin_gocr_core::OcrCapability::Writer => "writer",
        noko_plugin_gocr_core::OcrCapability::Deleter => "deleter",
    };
    Ok(json!({"kind": kind, "fields": {}}))
}
fn host(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["location"])?;
    noko_plugin_gocr_core::host_for_location(string(a, "location")?)
        .map(|s| json!(s))
        .map_err(|e| AdapterError::Domain(e.into()))
}
fn channel(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["authenticatedChannelId", "targetChannelId"])?;
    Ok(json!(noko_plugin_youtube_write::channel_matches(
        string(a, "authenticatedChannelId")?,
        string(a, "targetChannelId")?
    )))
}
fn url(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["scheme", "host", "path", "hasUserinfo", "hasPort"])?;
    let u = format!(
        "{}://{}{}{}{}",
        string(a, "scheme")?,
        if boolean(a, "hasUserinfo")? {
            "user@"
        } else {
            ""
        },
        string(a, "host")?,
        if boolean(a, "hasPort")? { ":444" } else { "" },
        string(a, "path")?
    );
    Ok(json!(noko_plugin_youtube_write::valid_upload_session_url(
        &u
    )))
}
fn video(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["sizeBytes", "titleLen", "descBytes"])?;
    let title = usize::try_from(nat(a, "titleLen")?)
        .map_err(|_| AdapterError::Domain("titleLen".into()))?;
    let desc = usize::try_from(nat(a, "descBytes")?)
        .map_err(|_| AdapterError::Domain("descBytes".into()))?;
    if title > 1000 || desc > 10000 {
        return Err(AdapterError::Domain("metadata too large".into()));
    }
    Ok(json!(noko_plugin_youtube_write::valid_video_upload(
        nat(a, "sizeBytes")?,
        &"x".repeat(title),
        &"x".repeat(desc)
    )))
}
fn caption(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["sizeBytes", "nameLen"])?;
    let name =
        usize::try_from(nat(a, "nameLen")?).map_err(|_| AdapterError::Domain("nameLen".into()))?;
    if name > 1000 {
        return Err(AdapterError::Domain("name too large".into()));
    }
    Ok(json!(noko_plugin_youtube_write::valid_caption_upload(
        nat(a, "sizeBytes")?,
        &"x".repeat(name)
    )))
}

fn credential_source(a: &Value) -> Result<Value, AdapterError> {
    use noko_google_auth::env::{TokenSource, select_token_source};
    keys(a, &["hasAccessToken", "hasTokenStoreJson", "hasSavedFile"])?;
    let source = select_token_source(
        boolean(a, "hasAccessToken")?,
        boolean(a, "hasTokenStoreJson")?,
        boolean(a, "hasSavedFile")?,
        false,
    );
    let kind = match source {
        TokenSource::Explicit => "explicit",
        TokenSource::Stored => "stored",
        TokenSource::Legacy => "legacy",
        TokenSource::None => "none",
    };
    Ok(json!({"kind": kind, "fields": {}}))
}
fn credential_source_relation(_a: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn capability<'a>(a: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    string(&a[key], "kind")
}
fn client_allows(a: &Value) -> Result<Value, AdapterError> {
    let (method, id) = match capability(a, "methodCap")? {
        "reader" => ("GET", "x"),
        "writer" => ("POST", "x"),
        "deleter" => ("DELETE", "x"),
        _ => return Err(AdapterError::Decode("methodCap".into())),
    };
    let ok = match capability(a, "clientCap")? {
        "reader" => noko_plugin_gocr_read::allows(method, id),
        "writer" => noko_plugin_gocr_write::allows(method, id),
        "deleter" => noko_plugin_gocr_delete::allows(method, id),
        _ => return Err(AdapterError::Decode("clientCap".into())),
    };
    Ok(json!(ok))
}
fn splice(a: &Value) -> Result<Value, AdapterError> {
    let mut object = serde_json::Map::new();
    for (flag, key) in [
        ("hasRawDocument", "rawDocument"),
        ("hasInlineDocument", "inlineDocument"),
        ("hasGcsDocument", "gcsDocument"),
    ] {
        if boolean(a, flag)? {
            object.insert(key.into(), json!({}));
        }
    }
    Ok(json!(
        noko_plugin_gocr_write::document_body(
            &Value::Object(object).to_string(),
            b"x",
            "text/plain"
        )
        .is_ok()
    ))
}
fn claims(a: &Value) -> Result<Value, AdapterError> {
    let iat = i64::try_from(nat(a, "iat")?).map_err(|_| AdapterError::Domain("iat".into()))?;
    let exp = i64::try_from(nat(a, "exp")?).map_err(|_| AdapterError::Domain("exp".into()))?;
    let result = noko_plugin_gocr_auth::formal_hooks::claims("subject", iat)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(result.iat == iat && result.exp == exp))
}
fn failure(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gocr_core::OcrCapability;
    let cap = match capability(a, "cap")? {
        "reader" => OcrCapability::Reader,
        "writer" => OcrCapability::Writer,
        "deleter" => OcrCapability::Deleter,
        _ => return Err(AdapterError::Decode("cap".into())),
    };
    let envelope =
        noko_plugin_gocr_core::error_envelope(cap, boolean(a, "isTransportOr5xx")?, "failed");
    Ok(json!({"outcomeUnknown": envelope["error"]["outcomeUnknown"], "retry": false}))
}
fn scope_allows(a: &Value) -> Result<Value, AdapterError> {
    let scope = match capability(a, "a")? {
        "readonly" => noko_plugin_youtube_core::YouTubeScope::Readonly,
        "forceSsl" => noko_plugin_youtube_core::YouTubeScope::ForceSsl,
        _ => return Err(AdapterError::Decode("scope".into())),
    };
    let allowed = match capability(a, "a_1")? {
        "readOp" => true,
        "writeOp" => scope.permits_write(),
        _ => return Err(AdapterError::Decode("op".into())),
    };
    Ok(json!(allowed))
}

fn poll_step(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gocr_read::{PollClock, wait_for_operation};
    use std::time::Duration;
    keys(a, &["now", "deadline", "interval"])?;
    let now = Duration::from_secs(nat(a, "now")?);
    let deadline = Duration::from_secs(nat(a, "deadline")?);
    let interval = Duration::from_secs(nat(a, "interval")?);
    if interval.is_zero() {
        return Err(AdapterError::Domain("interval must be positive".into()));
    }
    struct FirstSleep {
        now: Duration,
        deadline: Duration,
        observed: Option<Duration>,
    }
    impl PollClock for FirstSleep {
        fn now(&self) -> Duration {
            self.now
        }
        fn sleep(&mut self, duration: Duration) {
            self.observed = Some(duration);
            self.now = self.deadline;
        }
    }
    let mut clock = FirstSleep {
        now,
        deadline,
        observed: None,
    };
    let _: Result<_, noko_plugin_gocr_read::ReadError<()>> =
        wait_for_operation(&mut clock, "operations/test", deadline, interval, |_, _| {
            Ok(json!({"name":"operations/test", "done":false}))
        });
    Ok(json!(
        clock
            .observed
            .map(|duration| duration.as_secs().to_string())
    ))
}

fn linked_crates(
    a: &Value,
    executable: &str,
    prefix: &str,
    names: &[&str],
) -> Result<Value, AdapterError> {
    use std::sync::OnceLock;
    static GRAPH: OnceLock<Result<noko_archtest::metadata::WorkspaceGraph, String>> =
        OnceLock::new();
    let graph = GRAPH
        .get_or_init(|| {
            let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
            noko_archtest::metadata::WorkspaceGraph::load(&root).map_err(|e| e.to_string())
        })
        .as_ref()
        .map_err(|e| AdapterError::Rust(e.clone()))?;
    let closure = graph
        .normal_closures
        .get(executable)
        .ok_or_else(|| AdapterError::Domain(format!("missing executable {executable}")))?;
    keys(a, &["a"])?;
    Ok(Value::Array(
        names
            .iter()
            .filter(|name| closure.contains(&format!("{prefix}-{name}")))
            .map(|name| json!({"kind":name,"fields":{}}))
            .collect(),
    ))
}
fn ocr_linked_crates(a: &Value) -> Result<Value, AdapterError> {
    let executable = match capability(a, "a")? {
        "ocrReader" => "noko-google-document-ocr-reader",
        "ocrWriter" => "noko-google-document-ocr-writer",
        "ocrDeleter" => "noko-google-document-ocr-deleter",
        "ocrFull" => "noko-google-document-ocr",
        _ => return Err(AdapterError::Decode("a".into())),
    };
    linked_crates(
        a,
        executable,
        "noko-plugin-gocr",
        &["core", "auth", "read", "write", "delete", "cli"],
    )
}
fn youtube_linked_crates(a: &Value) -> Result<Value, AdapterError> {
    let executable = match capability(a, "a")? {
        "youtubeReader" => "noko-youtube-reader",
        "youtubeFull" => "noko-youtube",
        _ => return Err(AdapterError::Decode("a".into())),
    };
    linked_crates(
        a,
        executable,
        "noko-plugin-youtube",
        &["core", "read", "write", "cli"],
    )
}
fn pinned_executable(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &["a"])?;
    let arg = match capability(a, "a")? {
        "read" => "list",
        "collect" => "collect",
        "write" => "video-upload",
        _ => return Err(AdapterError::Decode("a".into())),
    };
    let command = noko_plugin_youtube_cli::parse_command(&[arg.to_owned()])
        .map_err(|e| AdapterError::Rust(e.into()))?;
    let executable = if noko_plugin_youtube_cli::enforce_reader(command).is_ok() {
        "youtubeReader"
    } else {
        "youtubeFull"
    };
    Ok(json!({"kind":executable,"fields":{}}))
}
fn chunk_failure(a: &Value) -> Result<Value, AdapterError> {
    keys(a, &[])?;
    let can_continue =
        noko_plugin_youtube_write::formal_hooks::chunk_can_continue(500, None, "bytes=0-9");
    if can_continue {
        return Err(AdapterError::Rust(
            "failed chunk unexpectedly continued".into(),
        ));
    }
    Ok(json!({"kind":"unknown","fields":{}}))
}
fn all_pages_step(a: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gocr_read::{ReadError, TokenLocation, all_pages};
    keys(
        a,
        &["cap", "pageCount", "maxPages", "seenTokens", "nextToken"],
    )?;
    let page_count = usize::try_from(nat(a, "pageCount")?)
        .map_err(|_| AdapterError::Domain("pageCount".into()))?;
    let max_pages = usize::try_from(nat(a, "maxPages")?)
        .map_err(|_| AdapterError::Domain("maxPages".into()))?;
    let next = string(a, "nextToken")?;
    let seen = a["seenTokens"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("seenTokens".into()))?;
    let mut tokens = Vec::new();
    for value in seen {
        let token = value
            .as_str()
            .ok_or_else(|| AdapterError::Decode("seenTokens".into()))?;
        if token.is_empty() || tokens.contains(&token.to_owned()) {
            return Err(AdapterError::Domain("unreachable seenTokens".into()));
        }
        tokens.push(token.to_owned());
    }
    if page_count == 0
        || max_pages == 0
        || max_pages > 10000
        || page_count > max_pages
        || tokens.len() >= page_count
    {
        return Err(AdapterError::Domain("unreachable pagination state".into()));
    }
    let mut i = 0usize;
    while tokens.len() + 1 < page_count {
        let token = format!("formal-padding-{i}");
        i += 1;
        if token != next && !tokens.contains(&token) {
            tokens.push(token);
        }
    }
    let method = match capability(a, "cap")? {
        "reader" => "GET",
        "writer" => "POST",
        "deleter" => "DELETE",
        _ => return Err(AdapterError::Decode("cap".into())),
    };
    let mut count = 0usize;
    let result = all_pages(
        method,
        "x",
        &mut serde_json::Map::new(),
        &mut serde_json::Map::new(),
        TokenLocation::Query,
        max_pages,
        |_, _| {
            count += 1;
            if count > page_count {
                return Err(());
            }
            let token = if count == page_count {
                next
            } else {
                &tokens[count - 1]
            };
            Ok(json!({"nextPageToken":token}))
        },
    );
    let decision = match result {
        Ok(_) => "done",
        Err(ReadError::CapabilityDenied) => "errorNonReader",
        Err(ReadError::PageLimit) => "errorPageLimit",
        Err(ReadError::RepeatedPageToken) => "errorRepeatedToken",
        Err(ReadError::Request(())) => "fetchNext",
        _ => return Err(AdapterError::Rust("unexpected pagination outcome".into())),
    };
    Ok(json!({"kind":decision,"fields":{}}))
}
