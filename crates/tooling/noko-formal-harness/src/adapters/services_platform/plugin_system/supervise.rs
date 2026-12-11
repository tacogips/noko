use crate::adapter::AdapterError;
use noko_events::sources::webhooky_supervise::{NextStep, next_step as supervise};
use noko_plugin::launcher::{PluginLaunchError, StreamEnd, StreamExit};
use serde_json::{Value, json};
use std::time::Duration;

fn nat(args: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(
        args.get(key)
            .ok_or_else(|| AdapterError::Decode(key.into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn backoff(args: &Value, key: &str) -> Result<Duration, AdapterError> {
    Ok(Duration::from_secs(nat(args, key)?))
}
fn productive(args: &Value) -> Result<bool, AdapterError> {
    args.get("productive")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("productive".into()))
}
fn exit(code: i32, signaled: bool, end: StreamEnd) -> Result<StreamExit, PluginLaunchError> {
    Ok(StreamExit {
        exit_code: code,
        signaled,
        records: 0,
        discarded_oversized: 0,
        end,
    })
}
pub(super) fn next_step(args: &Value) -> Result<Value, AdapterError> {
    let outcome = args
        .get("outcome")
        .ok_or_else(|| AdapterError::Decode("outcome".into()))?;
    let kind = outcome
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let result = match kind {
        "cancelled" => Err(PluginLaunchError::Cancelled),
        "grantDenied" => Err(PluginLaunchError::GrantDenied),
        "deadline" => exit(0, false, StreamEnd::Deadline),
        "transientFailure" => exit(1, false, StreamEnd::Exited),
        "exited" => {
            let fields = outcome
                .get("fields")
                .ok_or_else(|| AdapterError::Decode("fields".into()))?;
            let code = i32::try_from(nat(fields, "code")?)
                .map_err(|_| AdapterError::Domain("exit code exceeds i32".into()))?;
            let signaled = fields
                .get("signaled")
                .and_then(Value::as_bool)
                .ok_or_else(|| AdapterError::Decode("signaled".into()))?;
            exit(code, signaled, StreamEnd::Exited)
        }
        _ => return Err(AdapterError::Decode("outcome kind".into())),
    };
    let mut backoff = backoff(args, "backoff")?;
    let step = supervise(&result, productive(args)?, &mut backoff);
    Ok(match step {
        NextStep::Stop => json!({"kind":"stop", "fields":{}}),
        NextStep::RestartNow => json!({"kind":"restartNow", "fields":{}}),
        NextStep::RestartAfter(delay) => {
            json!({"kind":"restartAfter", "fields":{"secs":delay.as_secs().to_string()}})
        }
        NextStep::FailClosed(_) => json!({"kind":"failClosed", "fields":{}}),
    })
}
pub(super) fn next_backoff(args: &Value) -> Result<Value, AdapterError> {
    let seconds = nat(args, "b")?;
    let is_productive = productive(args)?;
    let mut backoff = Duration::from_secs(seconds);
    supervise(
        &exit(1, false, StreamEnd::Exited),
        is_productive,
        &mut backoff,
    );
    Ok(json!(backoff.as_secs().to_string()))
}
pub(super) fn next_backoff_diverges(args: &Value) -> bool {
    args.get("productive").and_then(Value::as_bool) == Some(true)
}
pub(super) fn next_backoff_divergence(_args: &Value, rust: &Value, oracle: &Value) -> bool {
    rust == "2" && oracle == "1"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saturated_backoff_calls_supervisor() {
        assert_eq!(
            next_backoff(&json!({"b": u64::MAX.to_string(), "productive": false})).unwrap(),
            json!("60")
        );
        assert!(next_step(
            &json!({"outcome":{"kind":"transientFailure","fields":{}},"productive":false,"backoff":u64::MAX.to_string()})
        ).is_ok());
    }
}
