use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_apple_core::{
    self as core, AppleCapabilityKind as Cap, AppleOpKind as Op, AppleRole as Role, TargetOs,
};
use noko_plugin_apple_writeretry::{self as retry, AppleWriteDecision, AppleWriteState};
use serde_json::{Value, json};
const MODULE: &str = "Plugins.SocialWebApple.ApplePlatformGate";
macro_rules! entry {
    ($n:literal,$f:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $n,
            kind: AdapterKind::Direct { call: $f },
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("evaluatePlatformGate", gate),
    entry!("isAppleWorkflowId", is_id),
    entry!("validateWorkflowPluginManifest", manifest),
    entry!("resolveWorkflowPluginId", resolve),
    entry!("authorizeAppleOp", authorize),
    entry!("decideAppleWriteRetry", decide),
    entry!("appleRetryDelay", delay),
];
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    field(v, k)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    field(v, k)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn natural(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(field(v, k)?).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn small(v: &Value, k: &str) -> Result<u32, AdapterError> {
    u32::try_from(natural(v, k)?).map_err(|_| AdapterError::Domain(k.into()))
}
fn variant<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    let x = field(v, k)?;
    keys(x, &["kind", "fields"])?;
    keys(field(x, "fields")?, &[])?;
    string(x, "kind")
}
fn keys(v: &Value, k: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, k)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn tag(k: &str) -> Value {
    json!({"kind":k,"fields":{}})
}
fn gate(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["os", "cap"])?;
    let os = match variant(v, "os")? {
        "macos" => TargetOs::Macos,
        "linux" => TargetOs::Linux,
        "other" => TargetOs::Other,
        _ => return Err(AdapterError::Decode("os".into())),
    };
    let cap = match variant(v, "cap")? {
        "eventKit" => Cap::EventKit,
        "notifications" => Cap::Notifications,
        "accessibility" => Cap::Accessibility,
        "phoneAudio" => Cap::PhoneAudio,
        "liveNotesMail" => Cap::LiveNotesMail,
        "pureSchemaValidation" => Cap::PureSchemaValidation,
        _ => return Err(AdapterError::Decode("cap".into())),
    };
    Ok(tag(match core::evaluate_platform_gate(os, cap) {
        core::GateResult::Allowed => "allowed",
        core::GateResult::PlatformUnavailable => "platformUnavailable",
    }))
}
fn is_id(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["id"])?;
    Ok(json!(core::is_apple_workflow_id(string(v, "id")?)))
}
fn manifest(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["pluginId"])?;
    Ok(
        match core::validate_workflow_plugin_manifest(string(v, "pluginId")?) {
            Ok(()) => json!({"ok":null}),
            Err(_) => json!({"error":tag("excludedByD16")}),
        },
    )
}
fn resolve(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["id"])?;
    Ok(match core::resolve_workflow_plugin_id(string(v, "id")?) {
        Ok(id) => json!({"ok":id}),
        Err(_) => json!({"error":tag("excludedByD16")}),
    })
}
fn authorize(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["role", "op"])?;
    let role = match variant(v, "role")? {
        "full" => Role::Full,
        "reader" => Role::Reader,
        _ => return Err(AdapterError::Decode("role".into())),
    };
    let op = match variant(v, "op")? {
        "query" => Op::Query,
        "mutation" => Op::Mutation,
        "hiddenPhoneAudio" => Op::HiddenPhoneAudio,
        _ => return Err(AdapterError::Decode("op".into())),
    };
    Ok(json!(core::authorize_apple_op(role, op)))
}
fn decide(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["f", "st"])?;
    let f = field(v, "f")?;
    keys(f, &["definitelyNotDispatched", "transient"])?;
    let st = field(v, "st")?;
    keys(st, &["retries", "maxRetries", "deadlineExceeded"])?;
    let failure = core::AppleWriteFailure {
        definitely_not_dispatched: boolean(f, "definitelyNotDispatched")?,
        transient: boolean(f, "transient")?,
    };
    let state = AppleWriteState {
        retries: small(st, "retries")?,
        max_retries: small(st, "maxRetries")?,
        deadline_exceeded: boolean(st, "deadlineExceeded")?,
    };
    Ok(tag(match retry::decide_apple_write_retry(failure, state) {
        AppleWriteDecision::Retry => "retry",
        AppleWriteDecision::StopFailed => "stopFailed",
        AppleWriteDecision::StopUnknown => "stopUnknown",
    }))
}
fn delay(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["initial", "attempt"])?;
    Ok(json!(
        retry::apple_retry_delay(natural(v, "initial")?, small(v, "attempt")?).to_string()
    ))
}

#[cfg(test)]
mod tests {
    #[test]
    fn replay_apple_platform_gate() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.ApplePlatformGate.jsonl");
        crate::vectors::replay_vectors(&path).expect("ApplePlatformGate vectors must replay");
    }
}
