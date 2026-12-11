//! Differential adapter for the pi launch admission policy.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_ai_agents::{
    core::ChildEnvironment,
    driver::{
        acp_external::opencode::{model_admitted, permission_outcome},
        pi_rpc::policy::{PiGrant, PiLaunchRequest, admit},
    },
};
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::path::PathBuf;

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Agents.AgentRpcAdmission",
        function: "cancelTerminal",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-ai-agents",
            item: "noko_ai_agents::driver::codex::session::interrupt_and_settle",
            why: "noko_ai_agents::driver::codex::session::interrupt_and_settle: The grace deadline and terminal decision are interleaved with connection calls, process lifecycle and async clock waits; exposing the model transition requires separating those effects.",
        }),
    },
    AdapterEntry {
        module: "Agents.AgentRpcAdmission",
        function: "opencodePermission",
        kind: AdapterKind::Direct { call: permission },
    },
    AdapterEntry {
        module: "Agents.AgentRpcAdmission",
        function: "admit",
        kind: AdapterKind::Direct { call: admission },
    },
];
fn admission(a: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(a, &["request"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let r = &a["request"];
    crate::canon::exact_keys(
        r,
        &[
            "driver",
            "launcherVerified",
            "model",
            "grantedModels",
            "liveGrant",
            "credentialPresent",
            "tools",
            "approvedTools",
        ],
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;

    let b = |key: &str| {
        r[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let list = |key: &str| -> Result<BTreeSet<String>, AdapterError> {
        serde_json::from_value::<Vec<String>>(r[key].clone())
            .map(|v| v.into_iter().collect())
            .map_err(|e| AdapterError::Decode(e.to_string()))
    };
    let model = r["model"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("model".into()))?;
    if r["driver"]["kind"] == "openCode" {
        let grants = list("grantedModels")?;
        if !b("launcherVerified")? || b("credentialPresent")? || grants.len() > 1 {
            return Err(AdapterError::Domain("OpenCode model-only fixture requires verified launcher, no credential and at most one grant".into()));
        }
        return Ok(json!(model_admitted(
            model,
            Some("opencode"),
            grants.iter().next().map(String::as_str)
        )));
    }
    if r["driver"]["kind"] != "pi" {
        return Err(AdapterError::Decode("driver".into()));
    }
    let mut credential = ChildEnvironment::new();
    if b("credentialPresent")? {
        credential.insert("OPENROUTER_API_KEY", "synthetic");
    }
    let grant = PiGrant {
        allowed_models: list("grantedModels")?,
        allowed_tools: list("approvedTools")?,
        live_credential: b("liveGrant")?,
    };
    let request = PiLaunchRequest {
        launcher: PathBuf::from(if b("launcherVerified")? {
            "/bin/sh"
        } else {
            "/nonexistent/noko-fixture"
        }),
        working_dir: PathBuf::from("/"),
        model: model.into(),
        tools: list("tools")?,
        credential,
    };
    Ok(json!(admit(&grant, &request).is_ok()))
}

fn permission(a: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(a, &["granted"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let granted = a["granted"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("granted".into()))?;
    let params = json!({
        "toolCall": {"kind": "read", "toolCallId": "fixture", "title": "Read"},
        "options": [
            {"kind": "allow_always", "optionId": "persistent", "name": "Always"},
            {"kind": "allow_once", "optionId": "once", "name": "Once"}
        ]
    });
    // A hostile host selection must not resurrect the filtered persistent option.
    let persistent = permission_outcome(&params, granted, Some("persistent"));
    if persistent["outcome"]["outcome"] != "cancelled" {
        return Err(AdapterError::Rust(
            "persistent permission unexpectedly accepted".into(),
        ));
    }
    let outcome = permission_outcome(&params, granted, Some("once"));
    Ok(json!(if outcome["outcome"]["outcome"] == "selected" {
        "allowOnce"
    } else {
        "deny"
    }))
}
