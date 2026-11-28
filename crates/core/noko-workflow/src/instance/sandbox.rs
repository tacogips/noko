//! Validated sandbox override declarations.
use crate::model::Admission;
use serde::{Deserialize, Serialize};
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
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Container {
    #[serde(default = "default_image")]
    pub image: String,
    #[serde(default = "default_runtime")]
    pub runtime: Runtime,
    #[serde(default = "egress")]
    pub network_policy: Network,
    #[serde(default)]
    pub mounts: Vec<Mount>,
}
fn yes() -> bool {
    true
}
fn default_image() -> String {
    "riela-builtin-addons:local".into()
}
fn default_runtime() -> Runtime {
    Runtime::Auto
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
            if c.image.is_empty()
                || c.image.starts_with('-')
                || c.image.chars().any(|x| x.is_whitespace() || x == '\0')
            {
                return Err("invalid container image");
            }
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
    use super::Sandbox;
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
}
