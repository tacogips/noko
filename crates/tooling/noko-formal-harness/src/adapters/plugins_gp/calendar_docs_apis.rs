use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_gdocs_read::PageLimit;
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "calendarBaseSpec",
        kind: AdapterKind::Direct {
            call: calendar_base_spec_actual,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "freeBusySpec",
        kind: AdapterKind::Direct {
            call: free_busy_spec,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "docScope",
        kind: AdapterKind::Direct { call: doc_scope },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "docCommands",
        kind: AdapterKind::Direct { call: doc_commands },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "exhaustedProviderFailureSpec",
        kind: AdapterKind::Direct {
            call: exhausted_provider_failure,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "calendarEndpointSegment",
        kind: AdapterKind::Direct {
            call: calendar_endpoint_segment,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "pagesFromSource",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-gdocs-read",
            item: "execute_pages",
            why: "execute_pages has no injectable in-memory page source",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "authorizeCommand",
        kind: AdapterKind::Direct {
            call: authorize_command,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "calendarBaseAccepted",
        kind: AdapterKind::Direct {
            call: calendar_base_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "freeBusyAccepted",
        kind: AdapterKind::Direct {
            call: free_busy_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "uploadSessionAccepted",
        kind: AdapterKind::Direct {
            call: upload_session_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "readerRejectsMutation",
        kind: AdapterKind::Direct {
            call: reader_rejects_mutation,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "inlineLimits",
        kind: AdapterKind::Direct {
            call: inline_limits,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "pageLimit",
        kind: AdapterKind::Direct { call: page_limit },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "defaultPageLimit",
        kind: AdapterKind::Direct {
            call: default_page_limit,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "ioCause",
        kind: AdapterKind::Direct { call: io_cause },
    },
    AdapterEntry {
        module: "Plugins.Google.CalendarDocsApis",
        function: "nextOffset",
        kind: AdapterKind::Direct { call: next_offset },
    },
];

fn exhausted_provider_failure(args: &Value) -> Result<Value, AdapterError> {
    let not_dispatched = args["notDispatched"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("notDispatched".into()))?;
    let listener = std::net::TcpListener::bind("127.0.0.1:0")
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    let address = listener
        .local_addr()
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    drop(listener);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    runtime.block_on(async {
        let writer = noko_plugin_gcal_write::CalendarWriter::with_loopback_base_url(
            0,
            &format!("http://{address}/"),
        )
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
        let cancel = tokio_util::sync::CancellationToken::new();
        if !not_dispatched {
            cancel.cancel();
        }
        let result = writer
            .raw_api("POST", "calendar", "write", None, "synthetic", &cancel)
            .await;
        match result {
            Err(noko_plugin_gcal_write::WriteError::Provider) => Ok(json!("provider_error")),
            Err(noko_plugin_gcal_write::WriteError::OutcomeUnknown) => Ok(json!("outcome_unknown")),
            other => Err(AdapterError::Rust(format!(
                "unexpected Calendar result: {other:?}"
            ))),
        }
    })
}

fn calendar_endpoint_segment(args: &Value) -> Result<Value, AdapterError> {
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

    let calendar = args["calendar"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("calendar".into()))?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| AdapterError::Rust(error.to_string()))?;
    runtime.block_on(async {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
            .mount(&server)
            .await;
        let reader = noko_plugin_gcal_read::CalendarReader::with_loopback_base_url(&server.uri())
            .map_err(|error| AdapterError::Rust(error.to_string()))?;
        let result = reader
            .events(
                calendar,
                "synthetic",
                &tokio_util::sync::CancellationToken::new(),
            )
            .await;
        if matches!(result, Err(noko_plugin_gcal_read::ReadError::Request)) {
            return Ok(Value::Null);
        }
        result.map_err(|error| AdapterError::Rust(error.to_string()))?;
        let requests = server
            .received_requests()
            .await
            .ok_or_else(|| AdapterError::Rust("mock request recording disabled".into()))?;
        let path = requests
            .first()
            .ok_or_else(|| AdapterError::Rust("missing calendar request".into()))?
            .url
            .path();
        let segment = path
            .strip_prefix("/calendars/")
            .and_then(|s| s.strip_suffix("/events"))
            .ok_or_else(|| AdapterError::Rust("unexpected calendar request path".into()))?;
        Ok(json!(segment))
    })
}

fn reader_rejects_mutation(args: &Value) -> Result<Value, AdapterError> {
    let words: Vec<String> = serde_json::from_value(args["args"].clone())
        .map_err(|_| AdapterError::Decode("args".into()))?;
    let mutation = words
        .first()
        .is_some_and(|word| matches!(word.as_str(), "create" | "update" | "delete"));
    Ok(json!(
        mutation && noko_plugin_gcal_cli::parse(&words, false).is_err()
    ))
}

fn inline_limits(args: &Value) -> Result<Value, AdapterError> {
    let number = |key: &str| -> Result<usize, AdapterError> {
        let value =
            crate::canon::decode_u64(&args[key]).map_err(|_| AdapterError::Decode(key.into()))?;
        usize::try_from(value).map_err(|_| AdapterError::Domain(key.into()))
    };
    let limits = noko_plugin_gdocs_core::InlineLimits::new(
        30.0,
        number("concurrency")?,
        number("queue")?,
        number("responseBytes")?,
    );
    Ok(json!([
        limits.concurrency.to_string(),
        limits.queue.to_string(),
        limits.response_bytes.to_string()
    ]))
}

fn page_limit(args: &Value) -> Result<Value, AdapterError> {
    let n = crate::canon::decode_u64(&args["n"]).map_err(|_| AdapterError::Decode("n".into()))?;
    let limit = u8::try_from(n).ok().and_then(|n| PageLimit::new(n).ok());
    Ok(json!(limit.map(|limit| limit.get().to_string())))
}

fn default_page_limit(_: &Value) -> Result<Value, AdapterError> {
    Ok(json!(PageLimit::default().get().to_string()))
}

fn next_offset(args: &Value) -> Result<Value, AdapterError> {
    let n = |key: &str| -> Result<usize, AdapterError> {
        let v =
            crate::canon::decode_u64(&args[key]).map_err(|_| AdapterError::Decode(key.into()))?;
        usize::try_from(v).map_err(|_| AdapterError::Decode(key.into()))
    };
    let range = if args["range"].is_null() {
        None
    } else {
        Some(
            args["range"]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("range".into()))?,
        )
    };
    Ok(json!(
        noko_plugin_gdocs_write::formal_hooks::next_offset(range, n("offset")?, n("total")?)
            .ok()
            .map(|v| v.to_string())
    ))
}

fn io_cause(args: &Value) -> Result<Value, AdapterError> {
    use std::io::ErrorKind;
    let kind = args["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let mapped = match kind {
        "connectionRefused" => ErrorKind::ConnectionRefused,
        "networkUnreachable" => ErrorKind::NetworkUnreachable,
        "timedOut" => ErrorKind::TimedOut,
        "interrupted" => ErrorKind::Interrupted,
        "connectionReset" => ErrorKind::ConnectionReset,
        "connectionAborted" => ErrorKind::ConnectionAborted,
        "other" | "nonIo" => ErrorKind::Other,
        _ => return Err(AdapterError::Decode("kind".into())),
    };
    let io_error = std::io::Error::from(mapped);
    let non_io = std::fmt::Error;
    let error: &(dyn std::error::Error + 'static) =
        if kind == "nonIo" { &non_io } else { &io_error };
    use noko_plugin_gcal_core::Cause;
    let result = match noko_plugin_gcal_write::formal_hooks::io_cause(error) {
        Cause::ConnectionRefused => "connectionRefused",
        Cause::NetworkUnreachable => "networkUnreachable",
        Cause::Timeout => "timeout",
        Cause::Canceled => "canceled",
        Cause::Reset => "reset",
        _ => "other",
    };
    Ok(json!(result))
}

fn calendar_base_accepted(args: &Value) -> Result<Value, AdapterError> {
    let scheme = args["scheme"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("scheme".into()))?;
    let flag = |name: &str| {
        args[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let host = if !flag("hasHost")? {
        ""
    } else if flag("loopback")? {
        "127.0.0.1"
    } else {
        "calendar.example"
    };
    let suffix = if flag("clean")? { "/" } else { "/?query=1" };
    let url = format!("{scheme}://{host}{suffix}");
    Ok(json!(noko_plugin_gcal_core::validate_base(&url).is_some()))
}

fn upload_session_accepted(args: &Value) -> Result<Value, AdapterError> {
    let scheme = args["scheme"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("scheme".into()))?;
    let host = args["host"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("host".into()))?;
    let clean = args["clean"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("clean".into()))?;
    let url = format!(
        "{scheme}://{host}/upload{}",
        if clean { "" } else { "#fragment" }
    );
    Ok(json!(
        noko_plugin_gdocs_write::formal_hooks::validate_session(&url).is_ok()
    ))
}

fn free_busy_accepted(args: &Value) -> Result<Value, AdapterError> {
    let number = |key: &str| {
        crate::canon::decode_u64(&args[key]).map_err(|_| AdapterError::Decode(key.into()))
    };
    let time = |key: &str| -> Result<String, AdapterError> {
        let value = i64::try_from(number(key)?).map_err(|_| AdapterError::Domain(key.into()))?;
        chrono::DateTime::from_timestamp(value, 0)
            .map(|v| v.to_rfc3339())
            .ok_or_else(|| AdapterError::Domain(key.into()))
    };
    let count =
        usize::try_from(number("items")?).map_err(|_| AdapterError::Domain("items".into()))?;
    if count > 100 {
        return Err(AdapterError::Domain("items".into()));
    }
    let flag = |key: &str| {
        args[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let id = if flag("itemsValid")? { "calendar" } else { "" };
    let mut query = json!({"timeMin":time("start")?, "timeMax":time("finish")?, "items":vec![json!({"id":id}); count]});
    if !flag("optionsValid")? {
        query["timeZone"] = json!("");
    }
    let maximum = if args.get("maximum").is_some() {
        number("maximum")?
    } else {
        u64::MAX
    };
    Ok(json!(
        noko_plugin_gcal_core::validate_free_busy_with_maximum(&query, maximum)
    ))
}

fn authorize_command(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
    let supplied: Vec<String> = serde_json::from_value(args["catalog"].clone())
        .map_err(|_| AdapterError::Decode("catalog".into()))?;
    let command = args["command"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("command".into()))?;
    for product in [DocProduct::Docs, DocProduct::Sheets, DocProduct::Drive] {
        for role in [DocRole::Reader, DocRole::Writer] {
            let actual = catalog::commands(product, role);
            if supplied
                .iter()
                .map(String::as_str)
                .eq(actual.iter().copied())
            {
                return Ok(json!(
                    catalog::authorize_command(product, role, command).is_ok()
                ));
            }
        }
    }
    Err(AdapterError::Domain("unknown catalog snapshot".into()))
}

fn doc_commands(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
    let product = match args["product"].as_str() {
        Some("docs") => DocProduct::Docs,
        Some("sheets") => DocProduct::Sheets,
        Some("drive") => DocProduct::Drive,
        _ => return Err(AdapterError::Decode("product".into())),
    };
    let role = match args["role"].as_str() {
        Some("reader") => DocRole::Reader,
        Some("writer") => DocRole::Writer,
        _ => return Err(AdapterError::Decode("role".into())),
    };
    Ok(json!(catalog::commands(product, role)))
}

fn doc_scope(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gdocs_core::{DocProduct, DocRole, scope};
    let product = match args["product"].as_str() {
        Some("docs") => DocProduct::Docs,
        Some("sheets") => DocProduct::Sheets,
        Some("drive") => DocProduct::Drive,
        _ => return Ok(Value::Null),
    };
    let role = match args["role"].as_str() {
        Some("reader") => DocRole::Reader,
        Some("writer") => DocRole::Writer,
        _ => return Ok(Value::Null),
    };
    Ok(json!(scope(product, role)))
}

fn calendar_base_spec_actual(args: &Value) -> Result<Value, AdapterError> {
    let scheme = args["scheme"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("scheme".into()))?;
    let host = args["host"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("host".into()))?;
    let loopback = args["loopback"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("loopback".into()))?;
    let has_host = args["hasHost"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("hasHost".into()))?;
    let clean = args["clean"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("clean".into()))?;
    if has_host != !host.is_empty() || loopback != (host == "127.0.0.1") {
        return Err(AdapterError::Domain("inconsistent parsed host".into()));
    }
    Ok(json!(
        noko_plugin_gcal_core::validate_pinned_base(&format!(
            "{scheme}://{host}/{}",
            if clean { "" } else { "?query=1" }
        ))
        .is_some()
    ))
}

fn free_busy_spec(args: &Value) -> Result<Value, AdapterError> {
    free_busy_accepted(args)
}
