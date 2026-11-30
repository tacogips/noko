//! Bounded vendor-hook parsing and redaction-safe capture.
use std::collections::BTreeMap;
use std::io::{self, Read};
use std::str::FromStr;

use noko_redact::{REDACTED_MARKER, Redactor};
use serde_json::{Value, json};

pub type EnvMap = BTreeMap<String, String>;
pub const MAX_INPUT_BYTES: u64 = 1024 * 1024;
pub const MAX_DEPTH: usize = 20;
pub const EVENTS: [&str; 34] = [
    "SessionStart",
    "PreToolUse",
    "PostToolUse",
    "BeforeTool",
    "AfterTool",
    "UserPromptSubmit",
    "BeforeAgent",
    "AfterAgent",
    "BeforeModel",
    "BeforeToolSelection",
    "AfterModel",
    "Notification",
    "Stop",
    "PostToolUseFailure",
    "PermissionRequest",
    "PermissionDenied",
    "SubagentStart",
    "SubagentStop",
    "InstructionsLoaded",
    "TaskCreated",
    "TaskCompleted",
    "ConfigChange",
    "CwdChanged",
    "FileChanged",
    "StopFailure",
    "Elicitation",
    "ElicitationResult",
    "WorktreeCreate",
    "WorktreeRemove",
    "PreCompress",
    "PreCompact",
    "PostCompact",
    "SessionEnd",
    "TeammateIdle",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Vendor {
    Codex,
    Claude,
    Cursor,
    Gemini,
}
impl FromStr for Vendor {
    type Err = HookError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "codex" => Ok(Self::Codex),
            "claude" | "claude-code" => Ok(Self::Claude),
            "cursor" => Ok(Self::Cursor),
            "gemini" => Ok(Self::Gemini),
            _ => Err(HookError::Vendor),
        }
    }
}

/// Returns the canonical spelling, or the original name for an unknown event.
#[must_use]
pub fn normalize_event(name: &str) -> &str {
    let key: String = name
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect();
    EVENTS
        .iter()
        .copied()
        .find(|event| event.to_lowercase() == key)
        .unwrap_or(name)
}

#[derive(Debug, PartialEq, Eq)]
pub enum HookError {
    Vendor,
    Input,
    TooLarge,
    InvalidJson,
    InvalidPayload,
    InvalidControls,
    MissingContext,
    Sink,
}
impl std::fmt::Display for HookError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "hook error: {self:?}")
    }
}
impl std::error::Error for HookError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Recording {
    Auto,
    Off,
    Required,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureMode {
    Redacted,
    MetadataOnly,
    Full,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Controls {
    pub recording: Recording,
    pub strict: bool,
    pub capture: CaptureMode,
}
impl Controls {
    pub fn from_env(env: &EnvMap) -> Result<Self, HookError> {
        let recording = match get(env, "NOKO_HOOK_RECORDING")
            .or_else(|| get(env, "RIELA_HOOK_RECORDING"))
            .unwrap_or("auto")
        {
            "auto" => Recording::Auto,
            "off" => Recording::Off,
            "required" => Recording::Required,
            _ => return Err(HookError::InvalidControls),
        };
        let capture = match get(env, "NOKO_HOOK_CAPTURE_RAW")
            .or_else(|| get(env, "RIELA_HOOK_CAPTURE_RAW"))
            .unwrap_or("redacted")
        {
            "redacted" => CaptureMode::Redacted,
            "metadata-only" => CaptureMode::MetadataOnly,
            "full" => CaptureMode::Full,
            _ => return Err(HookError::InvalidControls),
        };
        let strict = get(env, "NOKO_HOOK_STRICT")
            .or_else(|| get(env, "RIELA_HOOK_STRICT"))
            .is_some_and(|v| {
                ["1", "true", "yes"]
                    .iter()
                    .any(|s| v.eq_ignore_ascii_case(s))
            });
        Ok(Self {
            recording,
            strict,
            capture,
        })
    }
}
fn get<'a>(env: &'a EnvMap, key: &str) -> Option<&'a str> {
    env.get(key).map(String::as_str).filter(|s| !s.is_empty())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Context {
    pub workflow_id: String,
    pub workflow_execution_id: String,
    pub node_id: String,
    pub node_execution_id: String,
    pub manager_session_id: Option<String>,
    pub agent_backend: Option<String>,
}
fn resolve(env: &EnvMap) -> Option<Context> {
    Some(Context {
        workflow_id: get(env, "NOKO_WORKFLOW_ID")?.into(),
        workflow_execution_id: get(env, "NOKO_WORKFLOW_EXECUTION_ID")?.into(),
        node_id: get(env, "NOKO_NODE_ID")
            .or_else(|| get(env, "NOKO_MANAGER_STEP_ID"))?
            .into(),
        node_execution_id: get(env, "NOKO_NODE_EXEC_ID")
            .or_else(|| get(env, "NOKO_MANAGER_NODE_EXEC_ID"))?
            .into(),
        manager_session_id: get(env, "NOKO_MANAGER_SESSION_ID").map(str::to_owned),
        agent_backend: get(env, "NOKO_AGENT_BACKEND").map(str::to_owned),
    })
}

/// File input takes precedence over stdin. Dry-run is the only synthetic source.
pub enum Input<'a> {
    Stdin(&'a mut dyn Read),
    File(&'a mut dyn Read),
    DryRun,
}
pub fn read_payload(input: Input<'_>) -> Result<Value, HookError> {
    let reader = match input {
        Input::DryRun => {
            let payload =
                json!({"session_id":"dry-run", "hook_event_name":"SessionStart", "cwd":"."});
            return Ok(payload);
        }
        Input::Stdin(r) | Input::File(r) => r,
    };
    let mut bytes = Vec::new();
    reader
        .take(MAX_INPUT_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_: io::Error| HookError::Input)?;
    if bytes.len() as u64 > MAX_INPUT_BYTES {
        return Err(HookError::TooLarge);
    }
    serde_json::from_slice(&bytes).map_err(|_| HookError::InvalidJson)
}

#[derive(Debug, Clone, PartialEq)]
pub struct Capture {
    pub vendor: Vendor,
    pub event: String,
    pub session_id: String,
    pub context: Context,
    pub payload: Option<Value>,
}
pub trait Sink {
    fn record(&mut self, capture: Capture) -> Result<(), HookError>;
}
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Recorded,
    Skipped,
}

// Bound before invoking the recursive redactor. Redact keys as well as values, and cover
// upstream's broader sensitive-key categories which the generic redactor does not cover.
fn bound(value: Value, depth: usize, redactor: &Redactor) -> Value {
    if depth > MAX_DEPTH {
        return Value::String("[REDACTED: depth limit]".into());
    }
    match value {
        Value::Array(a) => Value::Array(
            a.into_iter()
                .map(|v| bound(v, depth + 1, redactor))
                .collect(),
        ),
        Value::Object(o) => Value::Object(
            o.into_iter()
                .map(|(k, v)| {
                    let lower = k.to_lowercase().replace(['_', '-'], "");
                    let sensitive = [
                        "authorization",
                        "apikey",
                        "secret",
                        "token",
                        "password",
                        "credential",
                        "privatekey",
                        "stdout",
                        "stderr",
                        "output",
                    ]
                    .iter()
                    .any(|s| lower.contains(s));
                    (
                        redactor.redact_str(&k),
                        if sensitive {
                            Value::String(REDACTED_MARKER.into())
                        } else {
                            bound(v, depth + 1, redactor)
                        },
                    )
                })
                .collect(),
        ),
        other => other,
    }
}
fn field<'a>(v: &'a Value, name: &str) -> Result<&'a str, HookError> {
    v.get(name)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or(HookError::InvalidPayload)
}
/// Captures only scrubbed content. Sink and context failures are best effort unless strict or required.
pub fn capture(
    vendor: Vendor,
    payload: Value,
    env: &EnvMap,
    redactor: &Redactor,
    sink: &mut dyn Sink,
) -> Result<Outcome, HookError> {
    let controls = Controls::from_env(env)?;
    if controls.recording == Recording::Off {
        return Ok(Outcome::Skipped);
    }
    let required = controls.strict || controls.recording == Recording::Required;
    let run = || -> Result<Capture, HookError> {
        let session = field(&payload, "session_id")?;
        let event = field(&payload, "hook_event_name")?;
        field(&payload, "cwd")?;
        if payload
            .get("transcript_path")
            .is_some_and(|v| !v.is_null() && !v.is_string())
            || payload.get("model").is_some_and(|v| !v.is_string())
        {
            return Err(HookError::InvalidPayload);
        }
        let context = resolve(env).ok_or(HookError::MissingContext)?;
        // The sink receives no unsanitized metadata, including trusted environment values.
        let clean = |s: &str| redactor.redact_str(s);
        let context = Context {
            workflow_id: clean(&context.workflow_id),
            workflow_execution_id: clean(&context.workflow_execution_id),
            node_id: clean(&context.node_id),
            node_execution_id: clean(&context.node_execution_id),
            manager_session_id: context.manager_session_id.as_deref().map(clean),
            agent_backend: context.agent_backend.as_deref().map(clean),
        };
        let event = clean(normalize_event(event));
        let session_id = clean(session);
        let payload = if controls.capture == CaptureMode::MetadataOnly {
            None
        } else {
            Some(redactor.redact_json(&bound(payload, 0, redactor)))
        };
        Ok(Capture {
            vendor,
            event,
            session_id,
            context,
            payload,
        })
    };
    match run().and_then(|record| sink.record(record)) {
        Ok(()) => Ok(Outcome::Recorded),
        Err(e) if required => Err(e),
        Err(_) => Ok(Outcome::Skipped),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[derive(Default)]
    struct Memory(Vec<Capture>);
    impl Sink for Memory {
        fn record(&mut self, c: Capture) -> Result<(), HookError> {
            self.0.push(c);
            Ok(())
        }
    }
    struct Fail;
    impl Sink for Fail {
        fn record(&mut self, _: Capture) -> Result<(), HookError> {
            Err(HookError::Sink)
        }
    }
    fn env() -> EnvMap {
        [
            ("NOKO_WORKFLOW_ID", "w"),
            ("NOKO_WORKFLOW_EXECUTION_ID", "e"),
            ("NOKO_NODE_ID", "n"),
            ("NOKO_NODE_EXEC_ID", "x"),
        ]
        .into_iter()
        .map(|(k, v)| (k.into(), v.into()))
        .collect()
    }
    fn payload() -> Value {
        json!({"session_id":"s", "hook_event_name":"pre-tool-use", "cwd":".", "nested":{"api_token":"dummy-value", "text":"dummy-value"}})
    }
    #[test]
    fn vendors_and_inventory() {
        for name in ["codex", "claude", "claude-code", "cursor", "gemini"] {
            assert!(name.parse::<Vendor>().is_ok());
        }
        assert_eq!("other".parse::<Vendor>(), Err(HookError::Vendor));
        assert_eq!(EVENTS.len(), 34);
        for event in EVENTS {
            assert_eq!(normalize_event(&event.to_lowercase()), event);
        }
        assert_eq!(normalize_event("new-event"), "new-event");
    }
    #[test]
    fn input_sources_and_limits() {
        let mut stdin = &b"{\"x\":1}"[..];
        assert_eq!(
            read_payload(Input::Stdin(&mut stdin)).ok(),
            Some(json!({"x":1}))
        );
        let mut file = &b"{\"x\":2}"[..];
        assert_eq!(
            read_payload(Input::File(&mut file)).ok(),
            Some(json!({"x":2}))
        );
        assert_eq!(
            read_payload(Input::DryRun)
                .ok()
                .and_then(|p| p.get("session_id").cloned()),
            Some(json!("dry-run"))
        );
        let bytes = vec![b' '; MAX_INPUT_BYTES as usize + 1];
        let mut r = bytes.as_slice();
        assert_eq!(read_payload(Input::Stdin(&mut r)), Err(HookError::TooLarge));
        let mut bad = &b"not json"[..];
        assert_eq!(
            read_payload(Input::Stdin(&mut bad)),
            Err(HookError::InvalidJson)
        );
    }
    #[test]
    fn controls_context_and_errors() {
        let mut e = env();
        e.insert("NOKO_MANAGER_STEP_ID".into(), "fallback".into());
        let mut sink = Memory::default();
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut sink),
            Ok(Outcome::Recorded)
        );
        assert_eq!(sink.0[0].context.node_id, "n");
        e.remove("NOKO_NODE_ID");
        assert_eq!(resolve(&e).map(|c| c.node_id), Some("fallback".into()));
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut Fail),
            Ok(Outcome::Skipped)
        );
        e.insert("NOKO_HOOK_STRICT".into(), "YES".into());
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut Fail),
            Err(HookError::Sink)
        );
        e.remove("NOKO_NODE_EXEC_ID");
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut sink),
            Err(HookError::MissingContext)
        );
        e.insert("NOKO_HOOK_STRICT".into(), "false".into());
        e.insert("NOKO_HOOK_RECORDING".into(), "required".into());
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut sink),
            Err(HookError::MissingContext)
        );
    }
    #[test]
    fn legacy_controls_affect_capture_and_sink_errors() {
        let mut e = env();
        let mut sink = Memory::default();
        e.insert("RIELA_HOOK_RECORDING".into(), "off".into());
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut sink),
            Ok(Outcome::Skipped)
        );
        assert!(sink.0.is_empty());

        e.remove("RIELA_HOOK_RECORDING");
        e.insert("RIELA_HOOK_CAPTURE_RAW".into(), "metadata-only".into());
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut sink),
            Ok(Outcome::Recorded)
        );
        assert_eq!(sink.0.len(), 1);
        assert!(sink.0[0].payload.is_none());

        e.insert("RIELA_HOOK_STRICT".into(), "true".into());
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut Fail),
            Err(HookError::Sink)
        );
        e.insert("NOKO_HOOK_STRICT".into(), "false".into());
        assert_eq!(
            capture(Vendor::Codex, payload(), &e, &Redactor::new(), &mut Fail),
            Ok(Outcome::Skipped)
        );
    }
    #[test]
    fn hook_control_precedence_defaults_and_invalid_enums() {
        let mut e = EnvMap::new();
        assert_eq!(
            Controls::from_env(&e),
            Ok(Controls {
                recording: Recording::Auto,
                strict: false,
                capture: CaptureMode::Redacted,
            })
        );
        for (canonical, legacy, value) in [
            ("NOKO_HOOK_RECORDING", "RIELA_HOOK_RECORDING", "off"),
            (
                "NOKO_HOOK_CAPTURE_RAW",
                "RIELA_HOOK_CAPTURE_RAW",
                "metadata-only",
            ),
            ("NOKO_HOOK_STRICT", "RIELA_HOOK_STRICT", "true"),
        ] {
            e.insert(canonical.into(), String::new());
            e.insert(legacy.into(), value.into());
        }
        assert_eq!(
            Controls::from_env(&e),
            Ok(Controls {
                recording: Recording::Off,
                strict: true,
                capture: CaptureMode::MetadataOnly,
            })
        );
        e.insert("NOKO_HOOK_RECORDING".into(), "required".into());
        e.insert("NOKO_HOOK_CAPTURE_RAW".into(), "full".into());
        e.insert("NOKO_HOOK_STRICT".into(), "false".into());
        assert_eq!(
            Controls::from_env(&e),
            Ok(Controls {
                recording: Recording::Required,
                strict: false,
                capture: CaptureMode::Full,
            })
        );
        for (canonical, legacy) in [
            ("NOKO_HOOK_RECORDING", "RIELA_HOOK_RECORDING"),
            ("NOKO_HOOK_CAPTURE_RAW", "RIELA_HOOK_CAPTURE_RAW"),
        ] {
            let mut invalid = EnvMap::new();
            invalid.insert(legacy.into(), "invalid".into());
            assert_eq!(
                Controls::from_env(&invalid),
                Err(HookError::InvalidControls)
            );
            invalid.insert(canonical.into(), "invalid".into());
            invalid.insert(
                legacy.into(),
                if legacy.ends_with("RECORDING") {
                    "auto"
                } else {
                    "redacted"
                }
                .into(),
            );
            assert_eq!(
                Controls::from_env(&invalid),
                Err(HookError::InvalidControls)
            );
        }
    }
    #[test]
    fn every_capture_mode_scrubs_and_bounds() {
        let mut redactor = Redactor::new();
        redactor.register_secret("dummy-value");
        for mode in ["redacted", "full", "metadata-only"] {
            let mut e = env();
            e.insert("NOKO_HOOK_CAPTURE_RAW".into(), mode.into());
            let mut p = payload();
            let mut deep = json!("dummy-value");
            for _ in 0..22 {
                deep = json!([deep]);
            }
            p["deep"] = deep;
            let mut sink = Memory::default();
            assert_eq!(
                capture(Vendor::Claude, p, &e, &redactor, &mut sink),
                Ok(Outcome::Recorded)
            );
            let rendered = format!("{:?}", sink.0);
            assert!(!rendered.contains("dummy-value"));
            if mode != "metadata-only" {
                assert!(rendered.contains("depth limit"));
            } else {
                assert!(sink.0[0].payload.is_none());
            }
        }
    }
}
