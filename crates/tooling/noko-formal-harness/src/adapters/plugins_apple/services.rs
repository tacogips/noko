use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "mutationArgumentsValid",
        kind: AdapterKind::Direct {
            call: mutation_arguments_valid,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "calendarCursorAccepted",
        kind: AdapterKind::Direct {
            call: calendar_cursor_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "calendarPage",
        kind: AdapterKind::Direct {
            call: calendar_page,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "validateTelUri",
        kind: AdapterKind::Direct {
            call: validate_tel_uri,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "matchAxButton",
        kind: AdapterKind::Direct {
            call: match_ax_button,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "encodeWithSecret",
        kind: AdapterKind::KnownDivergence {
            call: encode_with_secret,
            relation: encoding_divergence,
            finding: "P9-DIV-APPLE-ENCODING: Rust suppresses secret leaks that the model retains",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "redactionSafe",
        kind: AdapterKind::Direct {
            call: redaction_safe,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "readPage",
        kind: AdapterKind::Direct { call: read_page },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "planSearchWindows",
        kind: AdapterKind::Direct {
            call: plan_search_windows,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "resolveAudioDevice",
        kind: AdapterKind::Direct {
            call: resolve_audio_device,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "buildTelUri",
        kind: AdapterKind::Direct {
            call: build_tel_uri,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "pageLimit",
        kind: AdapterKind::Direct { call: page_limit },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "phonePreDispatchOutcome",
        kind: AdapterKind::KnownDivergence {
            call: phone_pre_dispatch,
            relation: phone_outcome_divergence,
            finding: "P9-DIV-APPLE-PHONE-OUTCOME: native pre-dispatch errors are reported unknown and not retry-safe",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "validPhoneNumber",
        kind: AdapterKind::Direct {
            call: valid_phone_number,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "errorExitCode",
        kind: AdapterKind::Direct {
            call: error_exit_code,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "placeCallHasNumber",
        kind: AdapterKind::Direct {
            call: place_call_has_number,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "selectOccurrence",
        kind: AdapterKind::Direct {
            call: select_occurrence,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "readLimit",
        kind: AdapterKind::Direct { call: read_limit },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "readCursorAccepted",
        kind: AdapterKind::Direct { call: read_cursor },
    },
    AdapterEntry {
        module: "Plugins.Apple.Services",
        function: "shouldRetryReadback",
        kind: AdapterKind::Direct {
            call: retry_readback,
        },
    },
];

fn number(input: &Value, name: &str) -> Result<usize, AdapterError> {
    input[name]
        .as_u64()
        .and_then(|v| usize::try_from(v).ok())
        .filter(|v| *v <= 64)
        .ok_or_else(|| AdapterError::Domain(format!("{name} must be at most 64")))
}
fn text<'a>(input: &'a Value, name: &str) -> Result<&'a str, AdapterError> {
    input[name]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(name.into()))
}
fn boolean(input: &Value, name: &str) -> Result<bool, AdapterError> {
    input[name]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(name.into()))
}
fn select_occurrence(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_calendar::{OccurrenceSelector, select_occurrence};
    use noko_plugin_apple_native::CalendarEventDto;
    let count = number(input, "matchingCount")?;
    let series = boolean(input, "seriesTarget")?;
    let date = boolean(input, "hasDate")?;
    let events = vec![
        CalendarEventDto {
            start: "date".into(),
            ..Default::default()
        };
        count
    ];
    let target = if series {
        OccurrenceSelector::Series
    } else {
        OccurrenceSelector::ThisEvent
    };
    Ok(json!(
        select_occurrence(&events, target, date.then_some("date")).is_ok()
    ))
}
fn read_limit(input: &Value) -> Result<Value, AdapterError> {
    let first = number(input, "first")?;
    let maximum = number(input, "maxItems")?;
    let args = json!({"first":first})
        .as_object()
        .cloned()
        .unwrap_or_default();
    let result = noko_plugin_apple_read::formal_hooks::paginate(
        json!(vec![0; 64]),
        &args,
        maximum as u32,
        "scope",
    );
    match result {
        Ok(value) => Ok(json!(value["items"].as_array().map_or(0, Vec::len))),
        Err(_) if first == 0 || maximum == 0 => Ok(json!(0)),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}
fn page_limit(input: &Value) -> Result<Value, AdapterError> {
    let first = number(input, "first")?;
    let maximum = number(input, "maxItems")?;
    let args = json!({"first":first})
        .as_object()
        .cloned()
        .unwrap_or_default();
    match noko_plugin_apple_read::formal_hooks::paginate(
        json!(vec![0; 64]),
        &args,
        maximum as u32,
        "scope",
    ) {
        Ok(value) => Ok(json!(value["items"].as_array().map_or(0, Vec::len))),
        Err(_) if first == 0 || maximum == 0 => Ok(Value::Null),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}
fn read_cursor(input: &Value) -> Result<Value, AdapterError> {
    let scope = text(input, "expectedScope")?;
    let cursor_scope = text(input, "cursorScope")?;
    let offset = number(input, "offset")?;
    let count = number(input, "itemCount")?;
    let cursor = if cursor_scope == "forged.cursor.payload" {
        cursor_scope.to_owned()
    } else {
        URL_SAFE_NO_PAD.encode(format!("{cursor_scope}:{offset}"))
    };
    let args = json!({"first":1,"after":cursor})
        .as_object()
        .cloned()
        .unwrap_or_default();
    Ok(json!(
        noko_plugin_apple_read::formal_hooks::paginate(json!(vec![0; count]), &args, 1, scope)
            .is_ok()
    ))
}
fn parse_error_code(input: &Value) -> Result<noko_plugin_apple_core::ErrorCode, AdapterError> {
    use noko_plugin_apple_core::ErrorCode;
    Ok(match text(input, "code")? {
        "INVALID_ARGUMENT" => ErrorCode::InvalidArgument,
        "INVALID_CONFIG" => ErrorCode::InvalidConfig,
        "CONFIG_NOT_FOUND" => ErrorCode::ConfigNotFound,
        "PERMISSION_DENIED" => ErrorCode::PermissionDenied,
        "FULL_DISK_ACCESS_REQUIRED" => ErrorCode::FullDiskAccessRequired,
        "MAIL_STORE_NOT_FOUND" => ErrorCode::MailStoreNotFound,
        "APP_UNAVAILABLE" => ErrorCode::AppUnavailable,
        "APPLE_EVENT_TIMEOUT" => ErrorCode::AppleEventTimeout,
        "TIMEOUT" => ErrorCode::Timeout,
        "NOT_FOUND" => ErrorCode::NotFound,
        "CONFLICT" => ErrorCode::Conflict,
        "AMBIGUOUS_TARGET" => ErrorCode::AmbiguousTarget,
        "DOMAIN_DISABLED" => ErrorCode::DomainDisabled,
        "WRITE_DISABLED_IN_READER" => ErrorCode::WriteDisabledInReader,
        "PLATFORM_UNAVAILABLE" => ErrorCode::PlatformUnavailable,
        "EXCLUDED_BY_D16" => ErrorCode::ExcludedByD16,
        "UNSUPPORTED_OPERATION" => ErrorCode::UnsupportedOperation,
        "GRAPHQL_SYNTAX_ERROR" => ErrorCode::GraphqlSyntaxError,
        "GRAPHQL_VALIDATION_ERROR" => ErrorCode::GraphqlValidationError,
        "INVALID_DOWNLOAD_KEY" => ErrorCode::InvalidDownloadKey,
        "FILE_TOO_LARGE" => ErrorCode::FileTooLarge,
        "STORAGE_ERROR" => ErrorCode::StorageError,
        "HELPER_UNAVAILABLE" => ErrorCode::HelperUnavailable,
        "AUDIO_DEVICE_UNAVAILABLE" => ErrorCode::AudioDeviceUnavailable,
        "WRITE_OUTCOME_UNKNOWN" => ErrorCode::WriteOutcomeUnknown,
        "NATIVE_FAILURE" => ErrorCode::NativeFailure,
        "INTERNAL_ERROR" => ErrorCode::InternalError,
        _ => return Err(AdapterError::Domain("unsupported error code".into())),
    })
}
fn retry_readback(input: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_plugin_apple_writeretry::should_retry_readback(
        parse_error_code(input)?
    )))
}

struct NoOsa;
impl noko_plugin_apple_osa::OsaRunner for NoOsa {
    fn run<'a>(
        &'a self,
        _: &'a str,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = Result<String, noko_plugin_apple_osa::OsaError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async { Ok(String::new()) })
    }
}
struct NoNotifier;
impl noko_plugin_apple_notifications::NotifierTransport for NoNotifier {
    fn call(
        &self,
        _: &noko_plugin_apple_notifications::Request,
    ) -> Result<noko_plugin_apple_notifications::Response, noko_plugin_apple_core::AppleError> {
        Err(noko_plugin_apple_core::AppleError::NativeFailure)
    }
}
fn mutation_arguments_valid(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_core::ErrorCode;
    use std::sync::Arc;
    let requires_input = boolean(input, "requiresInput")?;
    let requires_number = boolean(input, "requiresNumber")?;
    if requires_input == requires_number {
        return Err(AdapterError::Domain("select one mutation".into()));
    }
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let cache = noko_plugin_apple_filestore::CacheStore::open(dir.path())
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let key = noko_plugin_apple_filestore::HmacKeyCodec::new(b"01234567890123456789012345678901")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let deps = noko_plugin_apple_read::AppleDeps {
        native: Arc::new(PreDispatchFailure(ErrorCode::NotFound)),
        osa: Arc::new(NoOsa),
        notifier: Arc::new(NoNotifier),
        config: Default::default(),
        cache,
        key_codec: Arc::new(key),
        clock: Arc::new(|| 0),
        mail_store_path: dir.path().join("mail"),
    };
    let registry = noko_plugin_apple_write::FullRegistry::new(deps)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let args = if requires_input {
        if boolean(input, "inputIsObject")? {
            json!({"input":{"folder":"f","name":"n","body":"b"}})
        } else {
            json!({"input":0})
        }
    } else if boolean(input, "numberIsString")? {
        json!({"number":"123"})
    } else {
        json!({"number":0})
    };
    let args = args.as_object().cloned().unwrap_or_default();
    let result = noko_plugin_apple_write::formal_hooks::mutate(
        &registry,
        if requires_input {
            "createNote"
        } else {
            "placeCall"
        },
        &args,
    );
    Ok(json!(
        !matches!(result, Err(ref error) if error.code() == ErrorCode::InvalidArgument)
    ))
}
fn place_call_has_number(input: &Value) -> Result<Value, AdapterError> {
    mutation_arguments_valid(&json!({
        "requiresInput": false,
        "inputIsObject": false,
        "requiresNumber": true,
        "numberIsString": boolean(input, "valueIsString")?,
    }))
}
fn calendar_cursor_accepted(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_calendar::{Page, formal_hooks};
    use noko_plugin_apple_native::CalendarFilter;
    let filter = CalendarFilter {
        source: Some(text(input, "expectedScope")?.into()),
        ..Default::default()
    };
    let cursor_filter = CalendarFilter {
        source: Some(text(input, "cursorScope")?.into()),
        ..Default::default()
    };
    let mut cursor = formal_hooks::cursor_value(0, 0, &cursor_filter, 1);
    if text(input, "expectedCursor")? != text(input, "actualCursor")? {
        cursor.push('A');
    }
    let page = Page {
        limit: 1,
        cursor: Some(cursor),
    };
    Ok(json!(
        formal_hooks::paginate(&filter, &page, |_| Ok(vec![0])).is_ok()
    ))
}
fn calendar_page(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_calendar::{Page, formal_hooks};
    use noko_plugin_apple_native::CalendarFilter;

    let limit = number(input, "first")?.min(number(input, "maxItems")?);
    let count = number(input, "count")?;
    let offset = number(input, "offset")?;
    let same_scope = boolean(input, "sameScope")?;
    let filter = CalendarFilter {
        source: Some("scope".into()),
        ..Default::default()
    };
    let cursor_filter = CalendarFilter {
        source: Some(if same_scope { "scope" } else { "other" }.into()),
        ..Default::default()
    };
    let cursor = (offset != 0 || !same_scope)
        .then(|| formal_hooks::cursor_value(0, offset, &cursor_filter, limit));
    let page = Page { limit, cursor };
    let Ok(result) = formal_hooks::paginate(&filter, &page, |_| Ok((0..count).collect::<Vec<_>>()))
    else {
        return Ok(Value::Null);
    };
    let next = result
        .next_cursor
        .map(|cursor| -> Result<usize, AdapterError> {
            let raw = URL_SAFE_NO_PAD
                .decode(cursor)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let text = std::str::from_utf8(&raw).map_err(|e| AdapterError::Rust(e.to_string()))?;
            text.split(':')
                .nth(1)
                .and_then(|part| part.parse().ok())
                .ok_or_else(|| AdapterError::Rust("invalid returned calendar cursor".into()))
        })
        .transpose()?;
    Ok(json!({"items":result.items,"nextOffset":next}))
}

#[cfg(test)]
mod calendar_page_tests {
    use super::calendar_page;
    use serde_json::{Value, json};

    #[test]
    fn calendar_page_exercises_limits_and_scoped_cursor() {
        let input = json!({"first":3,"maxItems":2,"count":5,"offset":0,"sameScope":true});
        assert_eq!(
            calendar_page(&input).unwrap(),
            json!({"items":[0,1],"nextOffset":2})
        );
        let next = json!({"first":3,"maxItems":2,"count":5,"offset":2,"sameScope":true});
        assert_eq!(
            calendar_page(&next).unwrap(),
            json!({"items":[2,3],"nextOffset":4})
        );
        let other_scope = json!({"first":3,"maxItems":2,"count":5,"offset":2,"sameScope":false});
        assert_eq!(calendar_page(&other_scope).unwrap(), Value::Null);
        let zero = json!({"first":0,"maxItems":2,"count":5,"offset":0,"sameScope":true});
        assert_eq!(calendar_page(&zero).unwrap(), Value::Null);
    }
}
fn validate_tel_uri(input: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_apple_phone::validate_tel_uri(text(input, "uri")?).is_ok()
    ))
}
fn match_ax_button(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_native::{AxNodeDto, PhoneActionKind};
    let action = match text(input, "action")? {
        "place" => PhoneActionKind::Place,
        "answer" => PhoneActionKind::Answer,
        "decline" => PhoneActionKind::Decline,
        "end" => PhoneActionKind::End,
        "mute" => PhoneActionKind::Mute,
        "unmute" => PhoneActionKind::Unmute,
        "hold" => PhoneActionKind::Hold,
        "resume" => PhoneActionKind::Resume,
        _ => return Err(AdapterError::Domain("unknown action".into())),
    };
    let node = AxNodeDto {
        role: text(input, "role")?.into(),
        title: text(input, "title")?.into(),
        children: Vec::new(),
    };
    Ok(json!(
        noko_plugin_apple_phone::match_ax_button(&node, &action).is_ok()
    ))
}
fn encode_with_secret(input: &Value) -> Result<Value, AdapterError> {
    let secret = text(input, "secret")?;
    if !secret.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(AdapterError::Domain(
            "secret must contain only printable non-space ASCII".into(),
        ));
    }
    let value = text(input, "value")?;
    let encoded = match noko_plugin_apple_core::Encoder::new(false)
        .encode_with_secrets(json!(value), &[secret.to_owned()])
    {
        Ok(encoded) => encoded,
        Err(error) => {
            let modeled = if secret.len() < 4 {
                value.to_owned()
            } else {
                value.replace(secret, "[REDACTED]")
            };
            if !secret.is_empty()
                && (modeled.contains(secret)
                    || modeled.contains(&secret.to_ascii_lowercase())
                    || value.replace(secret, "").is_empty())
            {
                return Ok(json!({"redactionFailed": true}));
            }
            return Err(AdapterError::Rust(error.to_string()));
        }
    };
    serde_json::from_str(&encoded).map_err(|e| AdapterError::Rust(e.to_string()))
}
fn redaction_safe(input: &Value) -> Result<Value, AdapterError> {
    let secret = text(input, "secret")?;
    if secret.is_empty() {
        return Err(AdapterError::Domain("secret must not be empty".into()));
    }
    let encoded = encode_with_secret(input)?;
    if encoded == json!({"redactionFailed": true}) {
        return Ok(json!(true));
    }
    let value = encoded
        .as_str()
        .ok_or_else(|| AdapterError::Rust("encoded value is not a string".into()))?;
    Ok(json!(!value.contains(secret)))
}
fn encoding_divergence(args: &Value, actual: &Value, expected: &Value) -> bool {
    if actual == expected {
        return true;
    }
    let (Some(secret), Some(value), Some(expected)) = (
        args["secret"].as_str(),
        args["value"].as_str(),
        expected.as_str(),
    ) else {
        return false;
    };
    if secret.is_empty() {
        return false;
    }
    let modeled = if secret.len() < 4 {
        value.to_owned()
    } else {
        value.replace(secret, "[REDACTED]")
    };
    expected == modeled
        && (expected.contains(secret)
            || expected.contains(&secret.to_ascii_lowercase())
            || value.replace(secret, "").is_empty())
        && (actual == &json!({"redactionFailed": true})
            // Production redaction matches the registered secret exactly
            // (case-sensitive), so only the exact secret must be absent.
            || actual
                .as_str()
                .is_some_and(|actual| !actual.contains(secret)))
}

fn read_page(input: &Value) -> Result<Value, AdapterError> {
    let first = number(input, "first")?;
    let maximum = number(input, "maxItems")?;
    let count = number(input, "count")?;
    let offset = number(input, "offset")?;
    let scope = if boolean(input, "sameScope")? {
        "scope"
    } else {
        "other"
    };
    let cursor = URL_SAFE_NO_PAD.encode(format!("{scope}:{offset}"));
    let args = json!({"first":first,"after":cursor})
        .as_object()
        .cloned()
        .unwrap_or_default();
    let Ok(value) = noko_plugin_apple_read::formal_hooks::paginate(
        json!((0..count).collect::<Vec<_>>()),
        &args,
        maximum as u32,
        "scope",
    ) else {
        return Ok(Value::Null);
    };
    let next = value["next_cursor"]
        .as_str()
        .map(|cursor| -> Result<usize, AdapterError> {
            let decoded = URL_SAFE_NO_PAD
                .decode(cursor)
                .map_err(|e| AdapterError::Rust(e.to_string()))?;
            let text =
                std::str::from_utf8(&decoded).map_err(|e| AdapterError::Rust(e.to_string()))?;
            text.rsplit_once(':')
                .and_then(|(_, offset)| offset.parse().ok())
                .ok_or_else(|| AdapterError::Rust("invalid returned cursor".into()))
        })
        .transpose()?;
    Ok(json!({"items":value["items"],"nextOffset":next}))
}
fn plan_search_windows(input: &Value) -> Result<Value, AdapterError> {
    let day = |key| -> Result<chrono::DateTime<chrono::Utc>, AdapterError> {
        let seconds = i64::try_from(number(input, key)?)
            .map_err(|_| AdapterError::Domain("day out of range".into()))?
            * 86_400;
        chrono::DateTime::from_timestamp(seconds, 0)
            .ok_or_else(|| AdapterError::Domain("day out of range".into()))
    };
    let width = u32::try_from(number(input, "width")?)
        .map_err(|_| AdapterError::Domain("width out of range".into()))?;
    let windows =
        noko_plugin_apple_calendar::plan_search_windows(day("start")?, day("finish")?, width)
            .ok()
            .map(|windows| {
                windows
                    .into_iter()
                    .map(|(start, end)| (start.timestamp() / 86_400, end.timestamp() / 86_400))
                    .collect::<Vec<_>>()
            });
    Ok(json!(windows))
}
fn resolve_audio_device(input: &Value) -> Result<Value, AdapterError> {
    let names: Vec<String> = serde_json::from_value(input["names"].clone())
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    if names.iter().any(|name| !name.is_ascii()) || !text(input, "preferred")?.is_ascii() {
        return Err(AdapterError::Domain("device names must be ASCII".into()));
    }
    let devices: Vec<_> = names
        .into_iter()
        .map(|name| noko_plugin_apple_native::AudioDeviceDto {
            name,
            ..Default::default()
        })
        .collect();
    Ok(json!(
        noko_plugin_apple_phone::resolve_audio_device(&devices, text(input, "preferred")?)
            .ok()
            .map(|device| &device.name)
    ))
}
fn build_tel_uri(input: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_apple_phone::build_tel_uri(text(input, "number")?).ok()
    ))
}
fn valid_phone_number(input: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_apple_phone::build_tel_uri(text(input, "number")?).is_ok()
    ))
}
fn error_exit_code(input: &Value) -> Result<Value, AdapterError> {
    Ok(json!(parse_error_code(input)?.exit_code()))
}

struct PreDispatchFailure(noko_plugin_apple_core::ErrorCode);
impl noko_plugin_apple_native::NativeCapabilities for PreDispatchFailure {
    fn permissions_status(
        &self,
    ) -> Result<Vec<noko_plugin_apple_native::PermissionEntry>, noko_plugin_apple_core::AppleError>
    {
        Ok(Vec::new())
    }
    fn phone_action(
        &self,
        _: noko_plugin_apple_native::PhoneActionKind,
        _: &str,
    ) -> Result<noko_plugin_apple_native::PhoneActionResult, noko_plugin_apple_core::AppleError>
    {
        Err(noko_plugin_apple_core::AppleError::coded(
            self.0,
            "pre-dispatch failure",
        ))
    }
}
fn phone_pre_dispatch(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_core::{AppleError, ErrorCode};
    use noko_plugin_apple_native::PhoneActionKind;
    let code = match text(input, "code")? {
        "PERMISSION_DENIED" => ErrorCode::PermissionDenied,
        "INVALID_ARGUMENT" => ErrorCode::InvalidArgument,
        "NOT_FOUND" => ErrorCode::NotFound,
        _ => {
            return Err(AdapterError::Domain(
                "unsupported pre-dispatch error".into(),
            ));
        }
    };
    let mut config = noko_plugin_apple_config::AppleConfig::default();
    config.domains.phone_calls = true;
    let native = PreDispatchFailure(code);
    let error = noko_plugin_apple_phone::PhoneService::new(&config, &native)
        .perform_action(PhoneActionKind::Place, "123")
        .err()
        .ok_or_else(|| AdapterError::Rust("expected failure".into()))?;
    match error {
        AppleError::Coded { details, .. } => Ok(json!({
            "writeOutcome": details.get("writeOutcome"),
            "retrySafe": details.get("retrySafe").map(|v| v == "true"),
        })),
        _ => Err(AdapterError::Rust("missing outcome metadata".into())),
    }
}
fn phone_outcome_divergence(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == &json!({"writeOutcome":"unknown", "retrySafe":false})
        && expected == &json!({"writeOutcome":"none", "retrySafe":true})
}
#[cfg(test)]
mod outcome_tests {
    use super::*;
    #[test]
    fn phone_pre_dispatch_errors_report_unknown() {
        for code in ["PERMISSION_DENIED", "INVALID_ARGUMENT", "NOT_FOUND"] {
            let actual = phone_pre_dispatch(&json!({"code":code})).expect("mock call");
            assert!(phone_outcome_divergence(
                &json!({"code":code}),
                &actual,
                &json!({"writeOutcome":"none", "retrySafe":true})
            ));
        }
    }
}

#[cfg(test)]
mod hostile_cursor_tests {
    use super::*;

    #[test]
    fn forged_raw_read_cursor_is_rejected() {
        let args = json!({"first": 1, "after": "forged.raw.cursor"})
            .as_object()
            .cloned()
            .unwrap();
        assert!(
            noko_plugin_apple_read::formal_hooks::paginate(json!([1, 2]), &args, 2, "scope")
                .is_err()
        );
    }
}
