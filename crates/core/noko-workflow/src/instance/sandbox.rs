//! Validated sandbox override declarations.
use crate::model::Admission;
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Backend {
    Auto,
    Container,
    Seatbelt,
    Bubblewrap,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Network {
    Denied,
    EgressAllowed,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Runtime {
    Auto,
    /// Resolve the registered default runtime and image in the host environment.
    Default,
    AppleContainer,
    Docker,
    Podman,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Mount {
    pub source: String,
    pub target: String,
    #[serde(default = "yes")]
    pub read_only: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Credential {
    pub source: String,
    pub home_path: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", from = "ContainerWire")]
pub struct Container {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    pub runtime: Runtime,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runner_path: Option<String>,
    pub network_policy: Network,
    pub mounts: Vec<Mount>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ContainerWire {
    Settings(ContainerSettings),
    Registered(RegisteredContainer),
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum RegisteredContainer {
    Default,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ContainerSettings {
    #[serde(default, deserialize_with = "optional_field")]
    image: Option<String>,
    #[serde(default, deserialize_with = "optional_field")]
    runtime: Option<Runtime>,
    #[serde(default, deserialize_with = "optional_field")]
    profile: Option<String>,
    #[serde(default, deserialize_with = "optional_field")]
    runner_path: Option<String>,
    #[serde(default = "egress")]
    network_policy: Network,
    #[serde(default)]
    mounts: Vec<Mount>,
}

impl From<ContainerWire> for Container {
    fn from(wire: ContainerWire) -> Self {
        match wire {
            ContainerWire::Registered(RegisteredContainer::Default) => Self {
                image: None,
                runtime: Runtime::Default,
                profile: None,
                runner_path: None,
                network_policy: egress(),
                mounts: Vec::new(),
            },
            ContainerWire::Settings(settings) => {
                let runtime = settings.runtime.unwrap_or_else(|| {
                    if settings.image.is_some()
                        || settings.profile.is_some()
                        || settings.runner_path.is_some()
                    {
                        Runtime::Auto
                    } else {
                        Runtime::Default
                    }
                });
                let legacy_image = runtime == Runtime::Auto && settings.profile.is_none();
                Self {
                    image: settings.image.or_else(|| legacy_image.then(default_image)),
                    runtime,
                    profile: settings.profile,
                    runner_path: settings.runner_path,
                    network_policy: settings.network_policy,
                    mounts: settings.mounts,
                }
            }
        }
    }
}

pub(crate) fn optional_field<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

/// A node's validated container declaration before host-specific resolution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContainerSelection<'a> {
    Default,
    Runtime {
        runtime: &'a Runtime,
        image: Option<&'a str>,
        runner_path: Option<&'a str>,
    },
    Profile {
        name: &'a str,
        image: Option<&'a str>,
        runner_path: Option<&'a str>,
    },
}

pub(crate) fn select_container<'a>(
    runtime: &'a Runtime,
    profile: Option<&'a str>,
    image: Option<&'a str>,
    runner_path: Option<&'a str>,
) -> ContainerSelection<'a> {
    if *runtime == Runtime::Default {
        ContainerSelection::Default
    } else if let Some(name) = profile {
        ContainerSelection::Profile {
            name,
            image,
            runner_path,
        }
    } else {
        ContainerSelection::Runtime {
            runtime,
            image,
            runner_path,
        }
    }
}

pub(crate) fn validate_container_selection(
    runtime: &Runtime,
    profile: Option<&str>,
    image: Option<&str>,
    runner_path: Option<&str>,
) -> Result<(), &'static str> {
    if *runtime == Runtime::Default
        && (profile.is_some() || image.is_some() || runner_path.is_some())
    {
        return Err("default container cannot specify an override");
    }
    if let Some(name) = profile {
        if *runtime != Runtime::Auto {
            return Err("container profile conflicts with runtime");
        }
        if !(1..=64).contains(&name.len())
            || !name.as_bytes()[0].is_ascii_alphanumeric()
            || !name
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
            || matches!(
                name,
                "default" | "auto" | "apple-container" | "docker" | "podman"
            )
        {
            return Err("invalid container profile");
        }
    }
    if image.is_some_and(|image| {
        image.is_empty()
            || image.starts_with('-')
            || image
                .chars()
                .any(|character| character.is_whitespace() || character.is_control())
    }) {
        return Err("invalid container image");
    }
    if runner_path.is_some_and(|path| {
        !path.starts_with('/')
            || normalized(path) == "/"
            || path.bytes().any(|byte| byte < 32 || byte == 127)
            || path.split('/').any(|part| matches!(part, "." | ".."))
    }) {
        return Err("invalid container runner path");
    }
    Ok(())
}
fn yes() -> bool {
    true
}
fn default_image() -> String {
    "riela-builtin-addons:local".into()
}
fn egress() -> Network {
    Network::EgressAllowed
}
fn auto() -> Backend {
    Backend::Auto
}
fn denied() -> Network {
    Network::Denied
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Sandbox {
    #[serde(default = "auto")]
    pub backend: Backend,
    #[serde(default = "denied")]
    pub network_policy: Network,
    #[serde(default)]
    pub read_paths: Vec<String>,
    #[serde(default)]
    pub write_paths: Vec<String>,
    #[serde(default)]
    pub credential_paths: Vec<String>,
    #[serde(default)]
    pub credentials: Vec<Credential>,
    #[serde(default)]
    pub environment: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub container: Option<Container>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub ephemeral_home: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub credential_environment: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub admission: Option<Admission>,
}
fn normalized(path: &str) -> String {
    let mut stack = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => (),
            ".." => {
                stack.pop();
            }
            x => stack.push(x),
        }
    }
    format!("/{}", stack.join("/"))
}
fn valid_env(name: &str) -> bool {
    name.bytes()
        .next()
        .is_some_and(|c| c.is_ascii_alphabetic() || c == b'_')
        && name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
        && !matches!(
            name,
            "HOME" | "TMPDIR" | "TMP" | "TEMP" | "RIELA_ADDON_STATE_DIR" | "VEMNA_ADDON_STATE_DIR"
        )
        && !name.starts_with("LD_")
        && !name.starts_with("DYLD_")
}
impl Sandbox {
    /// Select a container declaration without consulting the host registry.
    ///
    /// An enabled container backend with no selector uses the registered default.
    #[must_use]
    pub fn container_selection(&self) -> Option<ContainerSelection<'_>> {
        if self.backend != Backend::Container {
            return None;
        }
        Some(
            self.container
                .as_ref()
                .map_or(ContainerSelection::Default, |container| {
                    select_container(
                        &container.runtime,
                        container.profile.as_deref(),
                        container.image.as_deref(),
                        container.runner_path.as_deref(),
                    )
                }),
        )
    }

    /// Validate the host and container admission rules before applying a patch.
    pub fn validate(&self) -> Result<(), &'static str> {
        if let Some(a) = &self.admission {
            let n = &a.directory_environment;
            if !n
                .bytes()
                .next()
                .is_some_and(|c| c.is_ascii_alphabetic() || c == b'_')
                || !n.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
                || !(1..=64).contains(&a.capacity)
                || a.weight == 0
                || a.weight > a.capacity
                || !(1..=3600).contains(&a.wait_timeout_seconds)
                || a.minimum_remaining_seconds > 3600
            {
                return Err("invalid admission");
            }
        }
        for path in self
            .read_paths
            .iter()
            .chain(&self.write_paths)
            .chain(&self.credential_paths)
            .chain(self.credentials.iter().map(|c| &c.source))
        {
            if !path.starts_with('/')
                || path.bytes().any(|b| b < 32 || b == 127)
                || normalized(path) == "/"
            {
                return Err("invalid sandbox path");
            }
        }
        let mut targets: Vec<&str> = Vec::new();
        for target in self
            .credentials
            .iter()
            .map(|c| c.home_path.as_str())
            .chain(self.credential_environment.values().map(String::as_str))
        {
            if target.starts_with('/')
                || target.bytes().any(|b| b < 32 || b == 127)
                || target.split('/').any(|s| matches!(s, "" | "." | ".."))
                || targets.iter().any(|other| {
                    *other == target
                        || target.starts_with(&format!("{other}/"))
                        || other.starts_with(&format!("{target}/"))
                })
            {
                return Err("invalid credential target");
            }
            targets.push(target);
        }
        if self.environment.iter().any(|n| !valid_env(n))
            || self
                .credential_environment
                .keys()
                .any(|n| !self.ephemeral_home || !valid_env(n) || self.environment.contains(n))
        {
            return Err("invalid sandbox environment");
        }
        if self.backend != Backend::Container && self.container.is_some() {
            return Err("container requires container backend");
        }
        if self.ephemeral_home
            && (self.backend != Backend::Container
                || !self.credentials.is_empty()
                || !self.credential_paths.is_empty()
                || !self.write_paths.is_empty()
                || self
                    .container
                    .as_ref()
                    .is_some_and(|c| c.mounts.iter().any(|m| !m.read_only)))
        {
            return Err("invalid ephemeral home");
        }
        if let Some(c) = &self.container {
            validate_container_selection(
                &c.runtime,
                c.profile.as_deref(),
                c.image.as_deref(),
                c.runner_path.as_deref(),
            )?;
            let mut targets = BTreeSet::new();
            for m in &c.mounts {
                let target = normalized(&m.target);
                if m.source.is_empty()
                    || m.source == "/"
                    || !m.target.starts_with('/')
                    || target == "/"
                    || m.source.contains(['\0', ',', ':'])
                    || m.target.contains(['\0', ',', ':'])
                    || !targets.insert(target)
                {
                    return Err("invalid container mount");
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::{ContainerSelection, Runtime, Sandbox};
    use crate::instance::NodePatch;
    use serde_json::json;
    #[test]
    fn policy_rejects_unsafe_sandbox_overrides() {
        let invalid = [
            json!({"environment":["HOME"]}),
            json!({"environment":["LD_PRELOAD"]}),
            json!({"credentials":[{"source":"/tmp/a","homePath":"a"},{"source":"/tmp/b","homePath":"a/b"}]}),
            json!({"backend":"container","ephemeralHome":true,"container":{"mounts":[{"source":"/tmp","target":"/data","readOnly":false}]}}),
            json!({"backend":"container","container":{"mounts":[{"source":"/a","target":"/x"},{"source":"/b","target":"/y/../x"}]}}),
            json!({"credentialEnvironment":{"SECRET":"a"}}),
            json!({"admission":{"directoryEnvironment":"DIR","capacity":1,"weight":2}}),
        ];
        for value in invalid {
            let sandbox: Sandbox = serde_json::from_value(value).unwrap();
            assert!(sandbox.validate().is_err());
        }
        let sandbox: Sandbox = serde_json::from_value(json!({"backend":"container","ephemeralHome":true,"credentialEnvironment":{"SECRET":"tokens/session"}})).unwrap();
        assert!(sandbox.validate().is_ok());
    }
    #[test]
    fn registered_default_forms_normalize_without_injecting_a_legacy_image() {
        for container in [
            json!("default"),
            json!({"runtime":"default"}),
            json!({}),
            json!({
                "networkPolicy":"denied",
                "mounts":[{"source":"/fixture/assets","target":"/assets"}]
            }),
        ] {
            let policy = container.get("networkPolicy").cloned();
            let mounts = container.get("mounts").cloned();
            let patch = NodePatch::decode(json!({
                "sandbox":{"backend":"container","container":container}
            }))
            .unwrap();
            let sandbox = patch.sandbox.unwrap();
            assert_eq!(
                sandbox.container_selection(),
                Some(ContainerSelection::Default)
            );
            let canonical = serde_json::to_value(&sandbox).unwrap();
            assert_eq!(canonical["container"]["runtime"], "default");
            assert!(canonical["container"].get("image").is_none());
            if let Some(policy) = policy {
                assert_eq!(canonical["container"]["networkPolicy"], policy);
            }
            if let Some(mounts) = mounts {
                assert_eq!(
                    canonical["container"]["mounts"][0]["target"],
                    mounts[0]["target"]
                );
            }
            assert_eq!(
                serde_json::from_value::<Sandbox>(canonical).unwrap(),
                sandbox
            );
        }

        let sandbox: Sandbox = serde_json::from_value(json!({"backend":"container"})).unwrap();
        assert_eq!(sandbox.validate(), Ok(()));
        assert_eq!(
            sandbox.container_selection(),
            Some(ContainerSelection::Default)
        );
        assert!(
            serde_json::to_value(sandbox)
                .unwrap()
                .get("container")
                .is_none()
        );
        let sandbox: Sandbox = serde_json::from_value(json!({})).unwrap();
        assert_eq!(sandbox.container_selection(), None);
    }

    #[test]
    fn explicit_legacy_container_inputs_keep_auto_runtime_and_image() {
        for (container, expected_image) in [
            (json!({"runtime":"auto"}), "riela-builtin-addons:local"),
            (
                json!({"runnerPath":"/usr/bin/podman"}),
                "riela-builtin-addons:local",
            ),
            (json!({"image":"fixture/node:v1"}), "fixture/node:v1"),
        ] {
            let sandbox: Sandbox = serde_json::from_value(json!({
                "backend":"container","container":container
            }))
            .unwrap();
            assert_eq!(sandbox.validate(), Ok(()));
            assert!(matches!(
                sandbox.container_selection(),
                Some(ContainerSelection::Runtime {
                    runtime: Runtime::Auto,
                    image: Some(image),
                    ..
                }) if image == expected_image
            ));
            let wire = serde_json::to_value(sandbox).unwrap();
            assert_eq!(wire["container"]["runtime"], "auto");
            assert_eq!(wire["container"]["image"], expected_image);
        }
    }

    #[test]
    fn container_profiles_and_overrides_stay_on_the_concrete_path() {
        let sandbox = |container| {
            NodePatch::decode(json!({
                "sandbox":{"backend":"container","container":container}
            }))
            .map(|patch| patch.sandbox.unwrap())
        };
        let registered = sandbox(json!({"profile":"Build-Linux"})).unwrap();
        assert_eq!(
            registered.container_selection(),
            Some(ContainerSelection::Profile {
                name: "Build-Linux",
                image: None,
                runner_path: None
            })
        );
        let configured = sandbox(json!({
            "profile":"Build-Linux","image":"example:local","runnerPath":"/usr/bin/podman"
        }))
        .unwrap();
        assert_eq!(
            configured.container_selection(),
            Some(ContainerSelection::Profile {
                name: "Build-Linux",
                image: Some("example:local"),
                runner_path: Some("/usr/bin/podman")
            })
        );
        assert!(sandbox(json!({"runtime":"podman","image":"example:local"})).is_ok());

        for invalid in [
            json!({"runtime":null}),
            json!({"runtime":"default","image":"example:local"}),
            json!({"runtime":"default","runnerPath":"/usr/bin/podman"}),
            json!({"runtime":"default","profile":"Build-Linux"}),
            json!({"runtime":"default","image":null}),
            json!({"runtime":"podman","profile":"Build-Linux"}),
            json!({"profile":"default"}),
            json!({"profile":"../name"}),
            json!({"profile":"Build-Linux","runnerPath":"podman"}),
            json!({"profile":"Build-Linux","image":"-local"}),
        ] {
            assert!(sandbox(invalid).is_err());
        }
        assert!(
            NodePatch::decode(json!({
                "sandbox":{"backend":"seatbelt","container":"default"}
            }))
            .is_err()
        );
    }
}
