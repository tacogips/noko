use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_ai_agents::{
    core::{EnvMap, PermissionDecision, PermissionMode, PermissionOption, PermissionOptionKind},
    driver::codex::{
        approvals::approval_response,
        translate::{Translation, translate},
    },
};
use serde_json::{Value, json};

fn invalid_params_code(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(
        noko_ai_agents::formal_hooks::invalid("").code.to_string()
    ))
}

macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: "Agents.CodexIsolatedResume",
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! hook {
    ($name:literal, $item:literal, $why:literal) => {
        entry!(
            $name,
            AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: "noko-ai-agents",
                item: $item,
                why: $why
            })
        )
    };
}
macro_rules! rel {
    ($name:literal, $call:ident, $why:literal) => {
        entry!(
            $name,
            AdapterKind::Relational {
                call: $call,
                relation: same_value,
                why: $why
            }
        )
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!(
        "invalidParamsCode",
        AdapterKind::Direct {
            call: invalid_params_code
        }
    ),
    rel!(
        "translateFlag",
        translate_flag,
        "Project a supported single CLI flag and valid synthetic value to the modeled outcome; output-schema file I/O is outside this domain."
    ),
    rel!(
        "translateSession",
        translate_session,
        "Project supported CLI flags and synthetic values to success or invalid parameters; output-schema file I/O is outside this domain."
    ),
    hook!(
        "authStagePermissions",
        "noko_ai_agents::driver::codex::home::provision",
        "noko_ai_agents::driver::codex::home::provision combines directory modes, private auth copies, links, pinned descriptors and ACL checks; extracting a pure plan requires separating filesystem effects."
    ),
    hook!(
        "planIsolation",
        "noko_ai_agents::driver::codex::home::provision",
        "noko_ai_agents::driver::codex::home::provision combines directory modes, private auth copies, links, pinned descriptors and ACL checks; extracting a pure plan requires separating filesystem effects."
    ),
    hook!(
        "applyChildWrite",
        "noko_ai_agents::driver::codex::home::provision",
        "The modeled child write is an operating-system child effect on paths created by noko_ai_agents::driver::codex::home::provision, not a callable production transition; modeling it requires an injected filesystem abstraction."
    ),
    hook!(
        "cleanup",
        "noko_ai_agents::driver::codex::homeauth::close_home",
        "noko_ai_agents::driver::codex::homeauth::close_home combines digest decisions with locks, publication and durable filesystem I/O; a pure cleanup transition requires separating effects."
    ),
    hook!(
        "teardownPlan",
        "noko_ai_agents::driver::codex::homeauth::{teardown,clear_directory,remove_container}",
        "noko_ai_agents::driver::codex::homeauth::{teardown,clear_directory,remove_container} performs descriptor operations inline; a pure teardown plan requires separating these effects."
    ),
    hook!(
        "applyTeardown",
        "noko_ai_agents::driver::codex::homeauth::{teardown,clear_directory,remove_container}",
        "noko_ai_agents::driver::codex::homeauth::{teardown,clear_directory,remove_container} performs descriptor operations inline; a modeled transition requires separating filesystem effects."
    ),
    hook!(
        "onCrash",
        "noko_ai_agents::driver::codex::session::CodexSession::prompt_inner",
        "noko_ai_agents::driver::codex::session::CodexSession::prompt_inner combines dead-state guards with asynchronous child wait and stop; exposing a model transition requires separating process lifecycle effects."
    ),
    hook!(
        "canStartTurn",
        "noko_ai_agents::driver::codex::session::CodexSession::prompt_inner",
        "noko_ai_agents::driver::codex::session::CodexSession::prompt_inner combines dead-state guards with asynchronous child wait and stop; exposing a model transition requires separating process lifecycle effects."
    ),
    rel!(
        "mapApproval",
        approval,
        "Project command approval responses onto the modeled accept/refuse decision."
    ),
];
fn same_value(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}
fn decode(s: &str) -> AdapterError {
    AdapterError::Decode(s.into())
}
fn tag(v: &Value) -> Result<&str, AdapterError> {
    v.get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| decode("kind"))
}
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn flag(v: &Value) -> Result<Vec<String>, AdapterError> {
    let args: &[&str] = match tag(v)? {
        "config" => &["--config", "model_reasoning_effort=high"],
        "enable" => &["--enable", "feature"],
        "disable" => &["--disable", "feature"],
        "strictConfig" => &["--strict-config"],
        "sandbox" => &["--sandbox", "workspace-write"],
        "askForApprovalValid" => &["--ask-for-approval", "on-request"],
        "askForApprovalOnFailure" => &["--ask-for-approval", "on-failure"],
        "fullAuto" => &["--full-auto"],
        "dangerouslyBypass" => &["--dangerously-bypass-approvals-and-sandbox"],
        "profile" => &["--profile", "test"],
        "image" => &["--image", "image.png"],
        "model" => &["--model", "model"],
        "cd" => &["--cd", "."],
        "ignoreUserConfig" => &["--ignore-user-config"],
        "ignoreRules" => &["--ignore-rules"],
        "ephemeral" => &["--ephemeral"],
        "skipGitRepoCheck" => &["--skip-git-repo-check"],
        "json" => &["--json"],
        "color" => &["--color", "never"],
        "unsupported" => {
            let name = v
                .pointer("/fields/name")
                .and_then(Value::as_str)
                .ok_or_else(|| decode("unsupported name"))?;
            if !name.starts_with("--unsupported-") {
                return Err(AdapterError::Domain(
                    "unsupported flag must use reserved synthetic prefix".into(),
                ));
            }
            return Ok(vec![name.into()]);
        }
        _ => {
            return Err(AdapterError::Domain(
                "flag outside supported synthetic domain".into(),
            ));
        }
    };
    Ok(args.iter().map(|s| (*s).to_owned()).collect())
}
fn translate_flag(v: &Value) -> Result<Value, AdapterError> {
    let x = v.get("x").ok_or_else(|| decode("x"))?;
    let result = translate(&flag(x)?, false, PermissionMode::Ask, &EnvMap::new());
    Ok(variant(match result {
        Err(_) => "invalidParams",
        Ok(t) if t == Translation::default() => "noop",
        Ok(_) => "mapped",
    }))
}
fn translate_session(v: &Value) -> Result<Value, AdapterError> {
    let flags = v
        .get("flags")
        .and_then(Value::as_array)
        .ok_or_else(|| decode("flags"))?;
    let resume = v
        .get("hasResumeId")
        .and_then(Value::as_bool)
        .ok_or_else(|| decode("hasResumeId"))?;
    let mut argv = Vec::new();
    for item in flags {
        argv.extend(flag(item)?);
    }
    Ok(variant(
        if translate(&argv, resume, PermissionMode::Ask, &EnvMap::new()).is_ok() {
            "mapped"
        } else {
            "invalidParams"
        },
    ))
}
fn approval(v: &Value) -> Result<Value, AdapterError> {
    let x = tag(v.get("x").ok_or_else(|| decode("x"))?)?;
    let options = [
        PermissionOption {
            id: "allow".into(),
            name: "Allow".into(),
            kind: PermissionOptionKind::AllowOnce,
        },
        PermissionOption {
            id: "deny".into(),
            name: "Deny".into(),
            kind: PermissionOptionKind::RejectOnce,
        },
    ];
    let (mode, decision, cancelled) = match x {
        "approved" => (
            PermissionMode::Ask,
            PermissionDecision::Selected("allow".into()),
            false,
        ),
        "declined" => (
            PermissionMode::Ask,
            PermissionDecision::Selected("deny".into()),
            false,
        ),
        "cancelled" => (PermissionMode::Ask, PermissionDecision::Cancelled, true),
        "unknownOption" => (
            PermissionMode::Ask,
            PermissionDecision::Selected("unknown".into()),
            false,
        ),
        "permissionNone" => (
            PermissionMode::None,
            PermissionDecision::Selected("allow".into()),
            false,
        ),
        _ => return Err(decode("approval input")),
    };
    let response = approval_response(
        "item/commandExecution/requestApproval",
        mode,
        &options,
        &decision,
        cancelled,
    )
    .ok_or_else(|| AdapterError::Rust("unknown method".into()))?;
    Ok(variant(
        if response.get("decision").and_then(Value::as_str) == Some("accept") {
            "accept"
        } else {
            "refuseOrCancel"
        },
    ))
}
