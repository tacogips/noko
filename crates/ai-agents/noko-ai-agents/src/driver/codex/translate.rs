//! Translation of supported Codex command-line options to app-server parameters.

use std::path::PathBuf;

use serde_json::Value;

use crate::core::{CodexError, EnvMap, PermissionMode};

/// Parameters used when starting or resuming a thread.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ThreadStartParams {
    pub model: Option<String>,
    pub cwd: Option<String>,
    pub sandbox: Option<String>,
    pub approval_policy: Option<String>,
    pub ephemeral: bool,
}

/// Defaults applied to every turn on the thread.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct TurnDefaults {
    pub effort: Option<String>,
    pub images: Vec<PathBuf>,
    pub output_schema: Option<Value>,
}

/// Translation result separated by the target app-server operation.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Translation {
    pub launch_args: Vec<String>,
    pub thread: ThreadStartParams,
    pub turn: TurnDefaults,
    pub private_home: bool,
    pub ephemeral: bool,
}

fn invalid(flag: &str) -> CodexError {
    CodexError::InvalidParams(format!("unsupported or invalid argument: {flag}"))
}

fn config_value(value: &str) -> (&str, &str) {
    value.split_once('=').unwrap_or((value, ""))
}

/// Translate only explicitly supported options; unknown positional data is never echoed.
pub fn translate(
    argv: &[String],
    has_resume_id: bool,
    permissions: PermissionMode,
    _env: &EnvMap,
) -> Result<Translation, CodexError> {
    let mut out = Translation::default();
    let mut iter = argv.iter();
    let mut approval_set = false;
    while let Some(arg) = iter.next() {
        let (flag, inline) = arg
            .split_once('=')
            .map_or((arg.as_str(), None), |(a, b)| (a, Some(b)));
        if inline.is_some()
            && matches!(
                flag,
                "--strict-config"
                    | "--full-auto"
                    | "--dangerously-bypass-approvals-and-sandbox"
                    | "--ignore-user-config"
                    | "--ignore-rules"
                    | "--ephemeral"
                    | "--skip-git-repo-check"
                    | "--json"
            )
        {
            return Err(invalid(flag));
        }
        let mut value = || {
            inline
                .map(str::to_owned)
                .or_else(|| iter.next().cloned())
                .ok_or_else(|| invalid(flag))
        };
        match flag {
            "-c" | "--config" => {
                let v = value()?;
                let (key, raw) = config_value(&v);
                if raw.is_empty() {
                    return Err(invalid(flag));
                }
                match key {
                    "model_reasoning_effort" => {
                        out.turn.effort = Some(raw.trim_matches('"').to_owned())
                    }
                    "approval_policy" => {
                        approval_set = true;
                        if raw.trim_matches('"') == "on-failure" {
                            return Err(invalid(flag));
                        }
                        out.launch_args.extend([flag.to_owned(), v]);
                    }
                    _ => out.launch_args.extend([flag.to_owned(), v]),
                }
            }
            "--enable" | "--disable" | "-p" | "--profile" => {
                out.launch_args.extend([flag.to_owned(), value()?])
            }
            "--strict-config" => out.launch_args.push(flag.to_owned()),
            "-s" | "--sandbox" => out.thread.sandbox = Some(value()?),
            "-a" | "--ask-for-approval" => {
                let v = value()?;
                if v == "on-failure" {
                    return Err(invalid(flag));
                }
                approval_set = true;
                out.thread.approval_policy = Some(v);
            }
            "--full-auto" => {
                approval_set = true;
                out.thread.approval_policy = Some("on-request".into());
                out.thread.sandbox = Some("workspace-write".into());
            }
            "--dangerously-bypass-approvals-and-sandbox" => {
                approval_set = true;
                out.thread.approval_policy = Some("never".into());
                out.thread.sandbox = Some("danger-full-access".into());
            }
            "-i" | "--image" => out.turn.images.push(PathBuf::from(value()?)),
            "-m" | "--model" => out.thread.model = Some(value()?),
            "-C" | "--cd" => out.thread.cwd = Some(value()?),
            "--output-schema" => {
                let path = value()?;
                let data = std::fs::read(path).map_err(|_| invalid(flag))?;
                let schema: Value = serde_json::from_slice(&data).map_err(|_| invalid(flag))?;
                if !schema.is_object() {
                    return Err(invalid(flag));
                }
                out.turn.output_schema = Some(schema);
            }
            "--ignore-user-config" | "--ignore-rules" => out.private_home = true,
            "--ephemeral" => {
                out.ephemeral = true;
                out.thread.ephemeral = true;
            }
            "--skip-git-repo-check" | "--json" => {}
            "--color" => {
                let _ = value()?;
            }
            _ => {
                return Err(invalid(if flag.starts_with('-') {
                    flag
                } else {
                    "positional"
                }));
            }
        }
    }
    if out.ephemeral && has_resume_id {
        return Err(CodexError::InvalidParams(
            crate::core::RESUME_REFUSED_EPHEMERAL.into(),
        ));
    }
    if !approval_set && permissions != PermissionMode::Ask {
        out.thread.approval_policy = Some("never".into());
    }
    Ok(out)
}
