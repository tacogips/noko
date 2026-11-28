//! Typed command, container and sleep execution declarations.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LockMode {
    Shared,
    Exclusive,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LockResource {
    pub name: String,
    pub mode: LockMode,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CommandLocks {
    pub directory_environment: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_directory: Option<String>,
    pub resources: Vec<LockResource>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub on_busy: Option<BusyAction>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub busy_payload: Option<Map<String, Value>>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BusyAction {
    Run,
}
impl CommandLocks {
    pub fn valid(&self) -> bool {
        let n = &self.directory_environment;
        if !n
            .bytes()
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            || !n.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
            || !(1..=16).contains(&self.resources.len())
            || (self.on_busy.is_some() && self.busy_payload.is_some())
            || self
                .default_directory
                .as_ref()
                .is_some_and(|d| d.is_empty() || d.len() > 4096)
        {
            return false;
        }
        let mut seen = BTreeSet::new();
        for r in &self.resources {
            if r.name.len() > 128
                || !r
                    .name
                    .bytes()
                    .next()
                    .is_some_and(|b| b.is_ascii_alphanumeric())
                || !r
                    .name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
                || !seen.insert(&r.name)
            {
                return false;
            }
        }
        self.busy_payload
            .as_ref()
            .is_none_or(|p| serde_json::to_vec(p).is_ok_and(|b| b.len() <= 65536))
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Cancellation {
    TerminateGroup,
    AwaitOwner,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FailureDiagnostics {
    pub schema: Map<String, Value>,
    #[serde(default = "max_bytes")]
    pub max_bytes: i64,
    #[serde(default)]
    pub path: Vec<String>,
}
fn max_bytes() -> i64 {
    16384
}
impl FailureDiagnostics {
    pub fn valid(&self) -> bool {
        (1..=65536).contains(&self.max_bytes)
            && self.path.len() <= 8
            && self
                .path
                .iter()
                .all(|key| !key.is_empty() && key.len() <= 64 && !key.chars().any(char::is_control))
            && self.schema.get("type").and_then(Value::as_str) == Some("object")
            && super::diagnostics::valid_schema(&Value::Object(self.schema.clone()), 0)
    }
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CommandExecution {
    #[serde(alias = "scriptPath")]
    pub executable: String,
    #[serde(default, alias = "argvTemplate")]
    pub arguments: Vec<String>,
    #[serde(default, alias = "envTemplate")]
    pub environment: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub working_directory: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authored_working_directory: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure_diagnostics: Option<FailureDiagnostics>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_locks: Option<CommandLocks>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cancellation_policy: Option<Cancellation>,
}
impl CommandExecution {
    pub fn valid(&self) -> bool {
        self.execution_locks
            .as_ref()
            .is_none_or(CommandLocks::valid)
            && self
                .failure_diagnostics
                .as_ref()
                .is_none_or(FailureDiagnostics::valid)
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SleepExecution {
    pub duration_ms: i64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ContainerExecution {
    pub image: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runner_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runner_path: Option<String>,
    #[serde(default)]
    pub command: Vec<String>,
    #[serde(default, alias = "envTemplate")]
    pub environment: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub working_directory: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authored_working_directory: Option<String>,
}
/// Decode a command execution, normalizing the legacy command field names.
pub fn decode_command(mut value: Value) -> Result<CommandExecution, String> {
    let map = value.as_object_mut().ok_or("command must be an object")?;
    if let Some(legacy) = map.remove("scriptPath")
        && !map.contains_key("executable")
    {
        let mut path = legacy
            .as_str()
            .ok_or("scriptPath must be a string")?
            .to_owned();
        if let Some(dir) = map
            .get("workingDirectory")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            && let Some(rest) = path.strip_prefix(&format!("{dir}/"))
        {
            path = format!("./{rest}");
        }
        map.insert("executable".into(), Value::String(path));
    }
    move_legacy(map, "arguments", "argvTemplate");
    move_legacy(map, "environment", "envTemplate");
    let command: CommandExecution = serde_json::from_value(value).map_err(|e| e.to_string())?;
    if !command.valid() {
        return Err("invalid command policy".into());
    }
    Ok(command)
}
fn move_legacy(map: &mut Map<String, Value>, canonical: &str, legacy: &str) {
    if let Some(value) = map.remove(legacy)
        && !map.contains_key(canonical)
    {
        map.insert(canonical.into(), value);
    }
}
/// Decode a container execution and materialize its canonical wire form.
pub fn decode_container(mut value: Value) -> Result<ContainerExecution, String> {
    let map = value.as_object_mut().ok_or("container must be an object")?;
    let build = map.remove("build");
    if !map.contains_key("image") {
        let image = build
            .as_ref()
            .and_then(Value::as_object)
            .and_then(|b| b.get("contextPath").or_else(|| b.get("containerfilePath")))
            .cloned()
            .unwrap_or_else(|| Value::String("local-build".into()));
        map.insert("image".into(), image);
    }
    let entrypoint = map.remove("entrypoint");
    let arguments = map.remove("argsTemplate");
    if !map.contains_key("command") {
        let mut command = Vec::new();
        for item in [entrypoint, arguments].into_iter().flatten() {
            command.extend(
                item.as_array()
                    .ok_or("container command fields must be arrays")?
                    .iter()
                    .cloned(),
            );
        }
        map.insert("command".into(), Value::Array(command));
    }
    move_legacy(map, "environment", "envTemplate");
    serde_json::from_value(value).map_err(|e| e.to_string())
}
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn command_lock_admission() {
        let command: CommandExecution = serde_json::from_value(json!({"executable":"echo", "executionLocks":{"directoryEnvironment":"LOCK_DIR", "resources":[{"name":"repo-main", "mode":"exclusive"}]}})).unwrap();
        assert!(command.valid());
        let mut locks = command.execution_locks.unwrap();
        locks.resources.push(locks.resources[0].clone());
        assert!(!locks.valid());
        locks.resources.pop();
        locks.directory_environment = "BAD-NAME".into();
        assert!(!locks.valid());
        locks.directory_environment = "LOCK_DIR".into();
        locks.on_busy = Some(BusyAction::Run);
        locks.busy_payload = Some(Map::new());
        assert!(!locks.valid());
    }
    #[test]
    fn legacy_execution_normalizes_to_canonical() {
        let command = decode_command(json!({"scriptPath":"/tmp/work/run", "workingDirectory":"/tmp/work", "argvTemplate":["a"]})).unwrap();
        assert_eq!(command.executable, "./run");
        assert_eq!(command.arguments, ["a"]);
        let container = decode_container(json!({"build":{"contextPath":"example"}, "entrypoint":["echo"], "argsTemplate":["hi"]})).unwrap();
        assert_eq!(container.image, "example");
        assert_eq!(container.command, ["echo", "hi"]);
        assert_eq!(decode_container(json!({})).unwrap().image, "local-build");
    }
}
