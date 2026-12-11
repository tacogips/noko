use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_gcal_core::{TokenUse, raw_api_token_use};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "uploadChunkStep",
        kind: AdapterKind::Direct {
            call: upload_chunk_step,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "calTransportAllowed",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "calWriteRetry",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "calWriteRetry",
        kind: AdapterKind::KnownDivergence {
            call: cal_retry,
            relation: calendar_stop,
            finding: "P9-DIV-GP-A-01: Rust caps retries at five.",
            applies: calendar_divergence_applies,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "docAllows",
        kind: AdapterKind::Direct { call: doc_allows },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "validUploadUrl",
        kind: AdapterKind::Direct {
            call: valid_upload_url,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "analyticsMapFailure",
        kind: AdapterKind::Direct { call: analytics },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "deleteConfirmValid",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-gdocs-core",
            item: "catalog::authorize_command / command confirmation flags",
            why: "catalog exposes confirmation flag names but no confirmation-value validator",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "rawApiTokenUse",
        kind: AdapterKind::Direct { call: raw_token },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "calModeAllowsRaw",
        kind: AdapterKind::Direct { call: cal_mode },
    },
    AdapterEntry {
        module: "Plugins.Google.DocsCalendarMutate",
        function: "calIsTerminalCause",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "calWriteRetry",
        }),
    },
];

fn doc_allows(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog::authorize_command};
    let role = match args["a"]["kind"].as_str() {
        Some("reader") => DocRole::Reader,
        Some("writer") => DocRole::Writer,
        _ => return Err(AdapterError::Decode("a".into())),
    };
    // Meta commands are handled by the CLI before catalog authorization.
    let command = match args["b"]["kind"].as_str() {
        Some("readCmd") => "document get",
        Some("writeCmd") => "document create",
        Some("metaCmd") => return Ok(json!(true)),
        _ => return Err(AdapterError::Decode("b".into())),
    };
    Ok(json!(
        authorize_command(DocProduct::Docs, role, command).is_ok()
    ))
}

fn raw_token(args: &Value) -> Result<Value, AdapterError> {
    let kind = |key: &str| {
        args.get(key)
            .and_then(|v| v.get("kind"))
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let method = match kind("a")? {
        "get" => "GET",
        "post" => "POST",
        "put" => "PUT",
        "patch" => "PATCH",
        "delete" => "DELETE",
        _ => return Err(AdapterError::Decode("a".into())),
    };
    let access = match kind("b")? {
        "auto" => "auto",
        "read" => "read",
        "write" => "write",
        _ => return Err(AdapterError::Decode("b".into())),
    };
    let selected =
        raw_api_token_use(method, access).ok_or_else(|| AdapterError::Domain("access".into()))?;
    Ok(
        json!({"kind": match selected { TokenUse::Read => "read", TokenUse::Write => "write" }, "fields": {}}),
    )
}

fn analytics(args: &Value) -> Result<Value, AdapterError> {
    use noko_httpx::Outcome;
    use noko_plugin_ganalytics_core::failure::{
        FailureCode, ResponseCompletion, analytics_map_failure,
    };
    let boolean = |k: &str| {
        args.get(k)
            .and_then(Value::as_bool)
            .ok_or_else(|| AdapterError::Decode(k.into()))
    };
    let kind = |k: &str| {
        args.get(k)
            .and_then(|v| v.get("kind"))
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode(k.into()))
    };
    let outcome = match kind("dispatchOutcome")? {
        "notDispatched" => Outcome::NotDispatched,
        "rejected" => Outcome::Rejected,
        "unknown" => Outcome::Unknown,
        _ => return Err(AdapterError::Decode("dispatchOutcome".into())),
    };
    let state = match kind("responseState")? {
        "complete" => ResponseCompletion::Complete,
        "incompleteSinkIO" => ResponseCompletion::IncompleteSinkIo,
        "incompleteCancelled" => ResponseCompletion::IncompleteCancelled,
        "incompleteBodyIO" => ResponseCompletion::IncompleteBodyIo,
        _ => return Err(AdapterError::Decode("responseState".into())),
    };
    let status = match args.get("httpStatus") {
        Some(Value::Null) => None,
        Some(v) => Some(
            crate::canon::decode_u64(v)
                .map_err(|_| AdapterError::Decode("httpStatus".into()))?
                .try_into()
                .map_err(|_| AdapterError::Domain("httpStatus".into()))?,
        ),
        None => return Err(AdapterError::Decode("httpStatus".into())),
    };
    let result = analytics_map_failure(
        boolean("isGet")?,
        boolean("didRefresh")?,
        outcome,
        status,
        state,
    );
    let code = match result.code {
        FailureCode::TransportFailed => "transportFailed",
        FailureCode::FileOperationFailed => "fileOperationFailed",
        FailureCode::AuthenticationFailed => "authFailed",
        FailureCode::RefreshAndResend => "refreshAndResend",
        FailureCode::ProviderRejected => "providerRejected",
        FailureCode::RateLimited => "rateLimited",
        FailureCode::UpstreamUnavailable => "upstreamUnavailable",
    };
    Ok(
        json!({"code":{"kind":code,"fields":{}}, "outcomeUnknown":result.outcome_unknown,"resend":result.resend}),
    )
}

fn cal_retry(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gcal_core::{Cause, RetryDecision, cal_write_retry};
    let f = &args["f"];
    let num =
        |v: &Value| crate::canon::decode_u64(v).map_err(|_| AdapterError::Decode("number".into()));
    let status = if f["status"].is_null() {
        None
    } else {
        Some(u16::try_from(num(&f["status"])?).map_err(|_| AdapterError::Domain("status".into()))?)
    };
    let attempt =
        u8::try_from(num(&args["attempt"])?).map_err(|_| AdapterError::Domain("attempt".into()))?;
    let max = u8::try_from(num(&args["maxRetries"])?)
        .map_err(|_| AdapterError::Domain("maxRetries".into()))?;
    let rate = args["isRateLimit403"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("isRateLimit403".into()))?;
    let retry_after = if args["retryAfterSec"].is_null() {
        None
    } else {
        Some(num(&args["retryAfterSec"])?)
    };
    let body: &[u8] = if rate {
        br#"{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}"#
    } else {
        b""
    };
    let stage = match f["stage"]["kind"].as_str() {
        Some("dns") => noko_httpx::Stage::Dns,
        Some("connect") => noko_httpx::Stage::Connect,
        Some("response") => noko_httpx::Stage::Response,
        _ => return Err(AdapterError::Domain("stage".into())),
    };
    let cause = match args["cause"]["kind"].as_str() {
        Some("noSuchHost") => Cause::NoSuchHost,
        Some("dnsTemporary") => Cause::DnsTemporary,
        Some("connectionRefused") => Cause::ConnectionRefused,
        Some("networkUnreachable") => Cause::NetworkUnreachable,
        Some("canceled") => Cause::Canceled,
        Some("timeout") => Cause::Timeout,
        Some("reset") => Cause::Reset,
        Some("other") => Cause::Other,
        _ => return Err(AdapterError::Decode("cause".into())),
    };
    let bytes = f["bytesWritten"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("bytesWritten".into()))?;
    let tracker = noko_httpx::DispatchTracker {
        best_stage: stage,
        observer_attached: !bytes,
        pre_handoff_failure_observed: !bytes,
        ever_handed_over: bytes,
        ..Default::default()
    };
    let result = cal_write_retry(
        &tracker,
        status,
        None,
        cause,
        body,
        retry_after,
        (attempt, max),
    );
    let kind = match result {
        RetryDecision::Retry => "retry",
        RetryDecision::OutcomeUnknown => "outcomeUnknown",
        _ => "stop",
    };
    Ok(json!({"kind":kind,"fields":{}}))
}
fn calendar_divergence_applies(args: &Value) -> bool {
    let (Ok(attempt), Ok(max)) = (
        crate::canon::decode_u64(&args["attempt"]),
        crate::canon::decode_u64(&args["maxRetries"]),
    ) else {
        return false;
    };
    let retry_after = if args["retryAfterSec"].is_null() {
        0
    } else if let Ok(value) = crate::canon::decode_u64(&args["retryAfterSec"]) {
        value
    } else {
        return false;
    };
    let status = &args["f"]["status"];
    if status.is_null() {
        let stage = args["f"]["stage"]["kind"].as_str();
        let cause = args["cause"]["kind"].as_str();
        let permitted = args["f"]["bytesWritten"] == false
            && matches!(
                (stage, cause),
                (
                    Some("dns"),
                    Some("noSuchHost" | "dnsTemporary" | "networkUnreachable" | "other")
                ) | (
                    Some("connect"),
                    Some("connectionRefused" | "networkUnreachable")
                )
            );
        permitted && attempt >= 5 && attempt < max
    } else {
        let Ok(status) = crate::canon::decode_u64(status) else {
            return false;
        };
        let rate_limited = status == 429 || (status == 403 && args["isRateLimit403"] == true);
        rate_limited && retry_after <= 60 && attempt >= 5 && attempt < max
    }
}

fn calendar_stop(args: &Value, actual: &Value, expected: &Value) -> bool {
    if calendar_divergence_applies(args) && expected["kind"] == "retry" {
        return actual["kind"] == "stop";
    }
    actual == expected
}

fn cal_mode(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gcal_core::{CalendarMode, authorize_raw};
    let mode = match args["mode"]["kind"].as_str() {
        Some("reader") => CalendarMode::Reader,
        Some("writer") => CalendarMode::Writer,
        _ => return Err(AdapterError::Decode("mode".into())),
    };
    let method = match args["method"]["kind"].as_str() {
        Some("get") => "GET",
        Some("post") => "POST",
        Some("put") => "PUT",
        Some("patch") => "PATCH",
        Some("delete") => "DELETE",
        _ => return Err(AdapterError::Decode("method".into())),
    };
    let access = match args["access"]["kind"].as_str() {
        Some("auto") => "auto",
        Some("read") => "read",
        Some("write") => "write",
        _ => return Err(AdapterError::Decode("access".into())),
    };
    Ok(json!(authorize_raw(mode, method, access)))
}

fn valid_upload_url(args: &Value) -> Result<Value, AdapterError> {
    let url = &args["u"];
    let field = |name: &str| {
        url[name]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let flag = |name: &str| {
        url[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let authority = format!(
        "{}{}{}",
        if flag("hasUserinfo")? { "user@" } else { "" },
        field("host")?,
        if flag("hasPort")? { ":444" } else { "" }
    );
    let raw = format!(
        "{}://{authority}/upload{}",
        field("scheme")?,
        if flag("hasFragment")? {
            "#fragment"
        } else {
            ""
        }
    );
    Ok(json!(
        noko_plugin_gdocs_write::formal_hooks::validate_session(&raw).is_ok()
    ))
}

// Replay a reachable initial upload step and observe whether the transport is called again.
fn upload_chunk_step(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gdocs_write::upload::{
        UploadError, UploadResponse, UploadTransport, resumable_upload,
    };
    use std::{future::Future, pin::Pin};
    struct Script {
        response: Option<Result<UploadResponse, noko_plugin_gdocs_write::upload::TransportError>>,
        next: Option<usize>,
    }
    impl UploadTransport for Script {
        fn send_chunk<'a>(
            &'a mut self,
            _: &'a url::Url,
            offset: usize,
            _: usize,
            _: &'a [u8],
        ) -> Pin<
            Box<
                dyn Future<
                        Output = Result<
                            UploadResponse,
                            noko_plugin_gdocs_write::upload::TransportError,
                        >,
                    > + Send
                    + 'a,
            >,
        > {
            let response = self.response.take();
            if response.is_none() {
                self.next = Some(offset);
            }
            Box::pin(async move {
                response.unwrap_or(Err(noko_plugin_gdocs_write::upload::TransportError))
            })
        }
    }
    let number = |v: &Value| -> Result<usize, AdapterError> {
        crate::canon::decode_u64(v)
            .map_err(|_| AdapterError::Decode("number".into()))?
            .try_into()
            .map_err(|_| AdapterError::Domain("number".into()))
    };
    let total = number(&args["st"]["total"])?;
    let offset = number(&args["st"]["offset"])?;
    let stalled = number(&args["st"]["stalledCount"])?;
    let end = number(&args["chunkEnd"])?;
    if total == 0
        || total > 1_048_576
        || offset != 0
        || stalled != 0
        || end != total.min(noko_plugin_gdocs_write::upload::CHUNK_SIZE)
    {
        return Err(AdapterError::Domain("unreachable upload state".into()));
    }
    let u = &args["sessionUrl"];
    let raw_url = |v: &Value| -> Result<String, AdapterError> {
        let s = |k: &str| v[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()));
        let b = |k: &str| v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
        Ok(format!(
            "{}://{}{}{} /upload{}",
            s("scheme")?,
            if b("hasUserinfo")? { "user@" } else { "" },
            s("host")?,
            if b("hasPort")? { ":444" } else { "" },
            if b("hasFragment")? { "#fragment" } else { "" }
        )
        .replace(" /", "/"))
    };
    let response = &args["resp"];
    let kind = response["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("resp".into()))?;
    let fields = &response["fields"];
    let reply = match kind {
        "transportFailed" => Err(noko_plugin_gdocs_write::upload::TransportError),
        "http2xx" => Ok(UploadResponse {
            status: 200,
            range: None,
            location: None,
        }),
        "http3xxOther" => Ok(UploadResponse {
            status: 302,
            range: None,
            location: None,
        }),
        "http4xx" => Ok(UploadResponse {
            status: 400,
            range: None,
            location: None,
        }),
        "http5xx" => Ok(UploadResponse {
            status: 500,
            range: None,
            location: None,
        }),
        "http308" => {
            let range = &fields["range"];
            let range = match range["kind"].as_str() {
                Some("absent") => None,
                Some("malformed") => Some("invalid".into()),
                Some("present") => {
                    Some(format!("bytes=0-{}", number(&range["fields"]["lastByte"])?))
                }
                _ => return Err(AdapterError::Decode("range".into())),
            };
            let location = if fields["location"].is_null() {
                None
            } else {
                Some(raw_url(&fields["location"])?)
            };
            Ok(UploadResponse {
                status: 308,
                range,
                location,
            })
        }
        _ => return Err(AdapterError::Decode("resp".into())),
    };
    let mut transport = Script {
        response: Some(reply),
        next: None,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let result = runtime.block_on(resumable_upload(
        &mut transport,
        &raw_url(u)?,
        &vec![0; total],
    ));
    let (status, next, stalled, resend) = match (result, transport.next) {
        (_, Some(0)) => ("retryZeroProgress", 0, 1, true),
        (_, Some(next)) => ("continueNext", next, 0, false),
        (Ok(()), None) => ("completed", total, 0, false),
        (Err(UploadError::ProviderError), None) => ("providerError", 0, 0, false),
        (Err(UploadError::OutcomeUnknown), None) => ("outcomeUnknown", 0, 0, false),
    };
    Ok(
        json!({"status":{"kind":status,"fields":{}},"nextOffset":next.to_string(),"nextStalled":stalled.to_string(),"resend":resend}),
    )
}
