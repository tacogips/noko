//! W10 adapters for pool limit resolution and TUI sandbox capability intersection.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_tui::delegator::SandboxCaps;
use noko_workflow::model::{AutonomousPoolConfig, AutonomousProfile, resolve_autonomous_pool};
use serde_json::{Value, json};

fn profile(args: &Value, name: &str) -> Result<AutonomousProfile, AdapterError> {
    match args.get(name).and_then(Value::as_str) {
        Some("economy") => Ok(AutonomousProfile::Economy),
        Some("throughput") => Ok(AutonomousProfile::Throughput),
        _ => Err(AdapterError::Decode(name.into())),
    }
}
fn slots(args: &Value, name: &str) -> Result<u32, AdapterError> {
    let value = args
        .get(name)
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode(name.into()))?;
    let value = value
        .parse::<u32>()
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    if value == 0 {
        return Err(AdapterError::Domain("slots must be positive".into()));
    }
    Ok(value)
}
fn resolve_slots(args: &Value) -> Result<Value, AdapterError> {
    let host = AutonomousPoolConfig {
        enabled: Some(true),
        max_slots: Some(slots(args, "hostMax")?),
        profile: Some(profile(args, "hostProfile")?),
        ..Default::default()
    };
    let topic = AutonomousPoolConfig {
        enabled: Some(true),
        max_slots: Some(slots(args, "requestedMax")?),
        profile: Some(profile(args, "requestProfile")?),
        ..Default::default()
    };
    let result = resolve_autonomous_pool(Some(&host), Some(&topic), None)
        .map_err(|e| AdapterError::Domain(e.into()))?;
    Ok(json!(result.max_slots.to_string()))
}
fn read_caps(value: &Value) -> Result<SandboxCaps, AdapterError> {
    let field = |name: &str| {
        value
            .get(name)
            .and_then(Value::as_bool)
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    Ok(SandboxCaps {
        workspace_write: field("allowWorkspaceWrite")?,
        network: field("allowNetwork")?,
        mutating_plugins: field("allowMutatingPlugins")?,
    })
}
fn intersect_caps(args: &Value) -> Result<Value, AdapterError> {
    let ceiling = read_caps(
        args.get("ceiling")
            .ok_or_else(|| AdapterError::Decode("ceiling".into()))?,
    )?;
    let requested = read_caps(
        args.get("requested")
            .ok_or_else(|| AdapterError::Decode("requested".into()))?,
    )?;
    let result = ceiling.intersect(requested);
    Ok(
        json!({"allowWorkspaceWrite":result.workspace_write,"allowNetwork":result.network,"allowMutatingPlugins":result.mutating_plugins}),
    )
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.AutonomousTaskPool",
        function: "resolveEffectiveMaxSlots",
        kind: AdapterKind::Relational {
            call: resolve_slots,
            relation: |_, a, b| a == b,
            why: "The shared domain uses positive u32 limits and projects the production host/topic merge to its maximum slots.",
        },
    },
    AdapterEntry {
        module: "Services.TuiBotOrchestrator",
        function: "intersectCaps",
        kind: AdapterKind::Direct {
            call: intersect_caps,
        },
    },
];
