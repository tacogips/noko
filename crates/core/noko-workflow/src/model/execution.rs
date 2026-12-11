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
    #[serde(
        default,
        deserialize_with = "crate::instance::sandbox::optional_field",
        skip_serializing_if = "Option::is_none"
    )]
    pub image: Option<String>,
    #[serde(
        default,
        deserialize_with = "crate::instance::sandbox::optional_field",
        skip_serializing_if = "Option::is_none"
    )]
    pub runtime: Option<crate::instance::sandbox::Runtime>,
    #[serde(
        default,
        deserialize_with = "crate::instance::sandbox::optional_field",
        skip_serializing_if = "Option::is_none"
    )]
    pub profile: Option<String>,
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
    // Riela package fields. Any shape decodes; a host interprets them when the
    // node runs and reports what it cannot honor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub network_policy: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resources: Option<Value>,
}
impl ContainerExecution {
    /// Return the D22 selection, using the registered default when no selector is present.
    ///
    /// Legacy execution with image or runner inputs keeps its prior fields.
    #[must_use]
    pub fn container_selection(&self) -> Option<crate::instance::sandbox::ContainerSelection<'_>> {
        use crate::instance::sandbox::{Runtime, select_container};

        if self.runtime.is_none() && self.profile.is_none() {
            return if self.image.is_none()
                && self.runner_kind.is_none()
                && self.runner_path.is_none()
            {
                Some(crate::instance::sandbox::ContainerSelection::Default)
            } else {
                None
            };
        }
        Some(select_container(
            self.runtime.as_ref().unwrap_or(&Runtime::Auto),
            self.profile.as_deref(),
            self.image.as_deref(),
            self.runner_path.as_deref(),
        ))
    }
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
    use crate::instance::sandbox::{Runtime, validate_container_selection};

    if value.as_str() == Some("default") {
        value = serde_json::json!({"runtime":"default"});
    }
    let map = value.as_object_mut().ok_or("container must be an object")?;
    let build = map.remove("build");
    if build.is_none()
        && ["runtime", "profile", "image", "runnerKind", "runnerPath"]
            .iter()
            .all(|key| !map.contains_key(*key))
    {
        map.insert("runtime".into(), Value::String("default".into()));
    }
    let runtime = map.get("runtime").and_then(Value::as_str);
    let profile = map.contains_key("profile");
    if runtime == Some("default")
        && (build.is_some() || map.contains_key("runnerPath") || map.contains_key("runnerKind"))
    {
        return Err("default container cannot specify an override".into());
    }
    let legacy_image = !profile && (runtime.is_none() || runtime == Some("auto"));
    if !map.contains_key("image") && (legacy_image || build.is_some()) {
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
    let execution: ContainerExecution = serde_json::from_value(value).map_err(|e| e.to_string())?;
    if execution.container_selection().is_some() {
        if execution.runner_kind.is_some() {
            return Err("container selection conflicts with legacy runner kind".into());
        }
        validate_container_selection(
            execution.runtime.as_ref().unwrap_or(&Runtime::Auto),
            execution.profile.as_deref(),
            execution.image.as_deref(),
            execution.runner_path.as_deref(),
        )?;
    }
    Ok(execution)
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
        assert_eq!(container.image.as_deref(), Some("example"));
        assert_eq!(container.command, ["echo", "hi"]);
        for input in [
            json!({"runnerKind":"docker"}),
            json!({"runnerPath":"/usr/bin/podman"}),
            json!({"image":"local-build"}),
        ] {
            let execution = decode_container(input).unwrap();
            assert_eq!(execution.image.as_deref(), Some("local-build"));
            assert!(execution.container_selection().is_none());
        }
        let explicit_auto = decode_container(json!({"runtime":"auto"})).unwrap();
        assert_eq!(explicit_auto.image.as_deref(), Some("local-build"));
        assert!(matches!(
            explicit_auto.container_selection(),
            Some(crate::instance::sandbox::ContainerSelection::Runtime {
                runtime: crate::instance::sandbox::Runtime::Auto,
                ..
            })
        ));
    }
    /// Host-interpreted fields never fail decoding, whatever their value.
    #[test]
    fn riela_container_fields_decode_and_round_trip() {
        let authored = json!({"runtime":"docker", "image":"a:local", "entrypoint":["node"],
            "argsTemplate":["{{workflowInput.name}}"], "workingDirectory":"/app",
            "networkPolicy":"disabled", "workspace":{"mode":"ephemeral","mountPath":"/workspace"},
            "resources":{"cpuMax":1,"memoryMaxMb":256,"pidsMax":64}});
        let execution = decode_container(authored.clone()).unwrap();
        assert_eq!(execution.command, ["node", "{{workflowInput.name}}"]);
        let wire = serde_json::to_value(&execution).unwrap();
        for key in [
            "networkPolicy",
            "workspace",
            "resources",
            "workingDirectory",
        ] {
            assert_eq!(wire[key], authored[key], "{key}");
        }
        assert!(decode_container(json!({"networkPolicy":7, "resources":[]})).is_ok());
        assert!(decode_container(json!({"unknownField":true})).is_err());
    }
    #[test]
    fn direct_container_execution_admits_registered_default_and_concrete_profile() {
        use crate::instance::sandbox::{ContainerSelection, Runtime};

        for input in [
            json!("default"),
            json!({"runtime":"default","command":["fixture"]}),
            json!({}),
            json!({"command":["fixture"],"environment":{"MODE":"test"}}),
            json!({"entrypoint":["fixture"],"argsTemplate":["--test"]}),
        ] {
            let execution = decode_container(input).unwrap();
            assert_eq!(
                execution.container_selection(),
                Some(ContainerSelection::Default)
            );
            let wire = serde_json::to_value(execution).unwrap();
            assert_eq!(wire["runtime"], "default");
            assert!(wire.get("image").is_none());
            assert_eq!(
                decode_container(wire).unwrap().container_selection(),
                Some(ContainerSelection::Default)
            );
        }
        let legacy = decode_container(json!({"runnerKind":"docker"})).unwrap();
        assert_eq!(legacy.image.as_deref(), Some("local-build"));
        assert_eq!(legacy.container_selection(), None);
        let explicit =
            decode_container(json!({"runtime":"podman","image":"example:local"})).unwrap();
        assert!(matches!(
            explicit.container_selection(),
            Some(ContainerSelection::Runtime {
                runtime: Runtime::Podman,
                image: Some("example:local"),
                ..
            })
        ));
        let profile = decode_container(json!({"profile":"Build-Linux"})).unwrap();
        assert_eq!(
            profile.container_selection(),
            Some(ContainerSelection::Profile {
                name: "Build-Linux",
                image: None,
                runner_path: None
            })
        );

        for invalid in [
            json!({"runtime":"default","image":"example:local"}),
            json!({"runtime":"default","runnerPath":"/usr/bin/podman"}),
            json!({"runtime":"default","runnerKind":"docker"}),
            json!({"runtime":"default","profile":"Build-Linux"}),
            json!({"runtime":"default","build":{"contextPath":"example"}}),
            json!({"runtime":null}),
        ] {
            assert!(decode_container(invalid).is_err());
        }
    }
}
