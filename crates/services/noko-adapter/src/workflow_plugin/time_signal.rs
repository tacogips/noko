use chrono::{DateTime, SecondsFormat, Timelike, Utc};
use chrono_tz::Tz;
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde_json::{Value, json};

fn invalid() -> AdapterError {
    AdapterError("invalid time-signal input or configuration".into())
}

pub(super) fn execute(
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    if request.cancel.is_cancelled() {
        return Err(AdapterError("plugin invocation cancelled".into()));
    }
    if authored.version.is_some_and(|version| version != "1") {
        return Err(invalid());
    }
    let text = |key: &str, limit: usize| -> Result<&str, AdapterError> {
        request
            .input
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && s.len() <= limit)
            .ok_or_else(invalid)
    };
    let scheduled = text("scheduledAt", 64)?;
    let timezone = text("timezone", 128)?;
    let zone: Tz = timezone.parse().map_err(|_| invalid())?;
    let date = DateTime::parse_from_rfc3339(scheduled).map_err(|_| invalid())?;
    let interval = match authored.config.and_then(|c| c.get("intervalMinutes")) {
        None => 5,
        Some(value) => value
            .as_u64()
            .or_else(|| {
                value
                    .as_str()
                    .and_then(|s| if s.len() > 20 { None } else { s.parse().ok() })
            })
            .or_else(|| {
                value.as_f64().and_then(|n| {
                    if n.is_finite() && n > 0.0 && n <= u32::MAX as f64 && n.fract() == 0.0 {
                        Some(n as u64)
                    } else {
                        None
                    }
                })
            })
            .filter(|n| *n > 0 && *n <= u32::MAX as u64)
            .ok_or_else(invalid)?,
    };
    let local = date.with_timezone(&zone);
    let local_time = local.format("%Y-%m-%d %H:%M").to_string();
    let announce = local.second() == 0 && u64::from(local.minute()) % interval == 0;
    let reply = if announce {
        format!("時報です。{timezone} の現在時刻は {local_time} です。")
    } else {
        String::new()
    };
    Ok(NodeOutcome {
        output: json!({
            "when": {"always": true, "should_announce": announce},
            "payload": {"status": "ok", "addon": "noko/time-signal", "shouldAnnounce": announce,
                "scheduledAt": date.with_timezone(&Utc).to_rfc3339_opts(SecondsFormat::Millis, true),
                "timezone": timezone, "intervalMinutes": interval, "localTime": local_time, "replyText": reply}
        }),
    })
}
