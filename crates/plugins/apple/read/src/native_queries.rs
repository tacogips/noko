use noko_plugin_apple_calendar::{CalendarService, Page};
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::{CalendarFilter, NativeCapabilities, PermissionState};
use noko_plugin_apple_permissions::PermissionsService;
use noko_plugin_apple_phone::PhoneService;
use serde::Serialize;
use serde_json::{Map, Value, json};

fn json_value(value: impl Serialize) -> Result<Value, AppleError> {
    serde_json::to_value(value)
        .map_err(|_| AppleError::coded(ErrorCode::NativeFailure, "Unable to encode result"))
}

/// Resolve queries backed by native Apple capabilities.
pub fn resolve_native_query(
    native: &dyn NativeCapabilities,
    config: &AppleConfig,
    field: &str,
    args: &Map<String, Value>,
) -> Option<Result<Value, AppleError>> {
    let calendar = CalendarService::new(native, config);
    let phone = PhoneService::new(config, native);
    Some(match field {
        "permissionsStatus" => {
            if config.domains.permissions {
                permissions_status(native)
            } else {
                Err(AppleError::coded(
                    ErrorCode::DomainDisabled,
                    "Permissions are disabled",
                ))
            }
        }
        "calendarSources" => calendar.sources().and_then(json_value),
        "calendars" => calendar.calendars().and_then(json_value),
        "calendarEvents" | "reminders" => (|| {
            let filter: CalendarFilter =
                serde_json::from_value(args.get("filter").cloned().unwrap_or_else(|| json!({})))
                    .map_err(|_| {
                        AppleError::coded(ErrorCode::InvalidArgument, "Invalid calendar filter")
                    })?;
            let limit = args
                .get("first")
                .and_then(Value::as_u64)
                .unwrap_or(u64::from(config.limits.max_items));
            let limit = usize::try_from(limit)
                .map_err(|_| AppleError::coded(ErrorCode::InvalidArgument, "Invalid page limit"))?;
            let page = Page {
                limit: limit.min(config.limits.max_items as usize),
                cursor: args.get("after").and_then(Value::as_str).map(str::to_owned),
            };
            if field == "calendarEvents" {
                let result = calendar.events(&filter, &page)?;
                Ok(json!({"items": result.items, "next_cursor": result.next_cursor}))
            } else {
                let result = calendar.reminders(&filter, &page)?;
                Ok(json!({"items": result.items, "next_cursor": result.next_cursor}))
            }
        })(),
        "contacts" => args
            .get("query")
            .and_then(Value::as_str)
            .ok_or_else(|| AppleError::coded(ErrorCode::InvalidArgument, "Missing query"))
            .and_then(|query| phone.contacts_search(query, config.limits.max_items as usize))
            .and_then(json_value),
        "audioDevices" => phone.audio_devices().and_then(json_value),
        _ => return None,
    })
}

/// Return the normalized permission status without requesting access.
pub fn permissions_status(native: &dyn NativeCapabilities) -> Result<Value, AppleError> {
    let entries = PermissionsService::status(native)?;
    Ok(json!({"permissions": entries.iter().map(|entry| json!({
        "domain": entry.domain.0,
        "state": match entry.state {
            PermissionState::Granted => "granted",
            PermissionState::Denied => "denied",
            PermissionState::Undetermined => "undetermined",
            PermissionState::Unavailable => "unavailable",
        }
    })).collect::<Vec<_>>() }))
}
