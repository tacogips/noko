//! Outbound lifecycle event delivery through the confined plugin launcher.
use std::time::Duration;

use noko_plugin::{
    launcher::{PluginLaunchOptions, PluginLauncher, PluginProcessOutput},
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{PluginId, PluginManifest},
    registry::PluginStore,
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::EventError;

/// An enabled plugin hook and the host admission policy used to inspect it.
pub struct HookTarget<'a> {
    pub store: &'a PluginStore,
    pub admission: &'a PluginAdmission,
    pub plugin: &'a PluginId,
    pub hook_name: &'a str,
}

/// Deliver a subscribed lifecycle event using a confined, scoped invocation.
pub async fn deliver(
    launcher: &PluginLauncher<'_>,
    target: HookTarget<'_>,
    event_name: &str,
    payload: &Value,
    options: PluginLaunchOptions<'_>,
    cancel: CancellationToken,
) -> Result<PluginProcessOutput, EventError> {
    let admitted = PluginLifecycle::new(target.store, target.admission)
        .admit_enabled(target.plugin)
        .map_err(|_| EventError::Invalid("plugin event delivery unavailable".into()))?;
    let event = event_envelope(admitted.manifest(), target.hook_name, event_name, payload)?;
    let digest = admitted.manifest_digest();
    launcher
        .run_event_for_digest(
            target.store,
            target.plugin,
            target.hook_name,
            &event,
            digest,
            options,
            cancel,
        )
        .await
        .map_err(|_| EventError::Invalid("plugin event delivery failed".into()))
}

/// An isolated default which grants no host scopes unless the caller opts in.
pub fn isolated_options(timeout: Duration) -> PluginLaunchOptions<'static> {
    PluginLaunchOptions::isolated(timeout)
}

/// Validate the subscription and construct the JSON delivered to the event hook.
pub fn event_envelope(
    manifest: &PluginManifest,
    hook_name: &str,
    event_name: &str,
    payload: &Value,
) -> Result<Value, EventError> {
    if !["session.", "workflow.", "bot."]
        .iter()
        .any(|prefix| event_name.starts_with(prefix) && event_name.len() > prefix.len())
    {
        return Err(EventError::Invalid(
            "unsupported plugin lifecycle event".into(),
        ));
    }
    if !manifest
        .events()
        .iter()
        .any(|hook| hook.name == hook_name && hook.on.iter().any(|event| event == event_name))
    {
        return Err(EventError::Invalid("plugin event is not subscribed".into()));
    }
    Ok(serde_json::json!({"event_name": event_name, "payload": payload}))
}
