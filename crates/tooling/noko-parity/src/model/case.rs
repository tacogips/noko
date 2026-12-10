use super::CaseId;
use serde::{Deserialize, Serialize};

/// Network isolation mode.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Netguard {
    Sandbox,
    Proxy,
    /// No outer OS sandbox: the product applies its own confinement (macOS
    /// refuses a nested restrictive Seatbelt profile, so Noko's plugin
    /// launcher cannot run under `sandbox`). Proxy variables still point at
    /// the loopback recording proxy and the canary still detects leaks.
    Product,
    /// No outer sandbox for either product, so that `sandbox run --backend
    /// seatbelt` can apply its own profile. Accepted only for cases whose
    /// commands do nothing but run curl against a declared loopback mock.
    NestedSeatbelt,
}

/// An ordered scenario operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    Cli {
        args: Vec<String>,
        timeout_ms: u64,

        env: std::collections::BTreeMap<String, String>,
    },
    Executable {
        program: String,
        args: Vec<String>,
        timeout_ms: u64,
        env: std::collections::BTreeMap<String, String>,
    },
    GitSetup {
        timeout_ms: u64,
        checkout_untracked: bool,
    },
    GitInspect {
        timeout_ms: u64,
    },
    CliStart {
        handle: String,
        args: Vec<String>,

        env: std::collections::BTreeMap<String, String>,
    },
    CliSignal {
        handle: String,
        signal: String,
        timeout_ms: u64,

        ready_file: Option<String>,
    },
    CliWait {
        handle: String,
        timeout_ms: u64,
    },
    BoundedRun {
        args: Vec<String>,

        env: std::collections::BTreeMap<String, String>,
        duration_ms: u64,
        signal: String,
        timeout_ms: u64,
    },
    DaemonStart {
        args: Vec<String>,

        env: std::collections::BTreeMap<String, String>,
        timeout_ms: u64,
        ready_file: Option<String>,
        port: Option<u16>,

        ready_port: Option<String>,
    },
    Http {
        method: String,
        url: String,
        body: Option<String>,

        headers: std::collections::BTreeMap<String, String>,
        timeout_ms: u64,
    },
    HttpStream {
        url: String,

        headers: std::collections::BTreeMap<String, String>,
        timeout_ms: u64,
        max_events: Option<usize>,
    },
    Shutdown {
        signal: String,
        timeout_ms: u64,
        port: Option<String>,
    },

    GraphQl {
        url: String,
        query: String,
        timeout_ms: u64,
    },
    Signal {
        signal: String,
        timeout_ms: u64,
    },
    Restart {
        timeout_ms: u64,
    },
    Wait {
        timeout_ms: u64,
    },
    FsSnapshot {
        root: Option<String>,

        exclude: Vec<String>,
        paths: Vec<String>,
        timeout_ms: u64,
    },
    Configured {
        step: Box<Step>,
        options: StepOptions,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "kebab-case", deny_unknown_fields)]
enum StepWire {
    Cli {
        args: Vec<String>,
        timeout_ms: u64,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        env: std::collections::BTreeMap<String, String>,
    },
    Executable {
        program: String,
        args: Vec<String>,
        timeout_ms: u64,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        env: std::collections::BTreeMap<String, String>,
    },
    GitSetup {
        timeout_ms: u64,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        checkout_untracked: bool,
    },
    GitInspect {
        timeout_ms: u64,
    },
    CliStart {
        handle: String,
        args: Vec<String>,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        env: std::collections::BTreeMap<String, String>,
    },
    CliSignal {
        handle: String,
        signal: String,
        timeout_ms: u64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ready_file: Option<String>,
    },
    CliWait {
        handle: String,
        timeout_ms: u64,
    },
    BoundedRun {
        args: Vec<String>,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        env: std::collections::BTreeMap<String, String>,
        duration_ms: u64,
        signal: String,
        timeout_ms: u64,
    },
    DaemonStart {
        args: Vec<String>,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        env: std::collections::BTreeMap<String, String>,
        timeout_ms: u64,
        ready_file: Option<String>,
        port: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ready_port: Option<String>,
    },
    Http {
        method: String,
        url: String,
        body: Option<String>,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        headers: std::collections::BTreeMap<String, String>,
        timeout_ms: u64,
    },
    HttpStream {
        url: String,
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        headers: std::collections::BTreeMap<String, String>,
        timeout_ms: u64,
        max_events: Option<usize>,
    },
    Shutdown {
        signal: String,
        timeout_ms: u64,
        port: Option<String>,
    },
    #[serde(rename = "graphql")]
    GraphQl {
        url: String,
        query: String,
        timeout_ms: u64,
    },
    Signal {
        signal: String,
        timeout_ms: u64,
    },
    Restart {
        timeout_ms: u64,
    },
    Wait {
        timeout_ms: u64,
    },
    FsSnapshot {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        root: Option<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        exclude: Vec<String>,
        paths: Vec<String>,
        timeout_ms: u64,
    },
}

/// Optional per-step product-specific invocation and identity.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StepOptions {
    pub name: Option<String>,
    pub difference: Option<String>,
    pub args_noko: Option<Vec<String>>,
    pub args_riela: Option<Vec<String>>,
    pub env_noko: Option<std::collections::BTreeMap<String, String>>,
    pub env_riela: Option<std::collections::BTreeMap<String, String>>,
}

impl Serialize for Step {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::Error as _;
        if let Step::Configured { step, options } = self {
            let mut value = serde_json::to_value(step).map_err(S::Error::custom)?;
            let object = value
                .as_object_mut()
                .ok_or_else(|| S::Error::custom("step is not an object"))?;
            let options = serde_json::to_value(options).map_err(S::Error::custom)?;
            for (key, value) in options
                .as_object()
                .ok_or_else(|| S::Error::custom("options are not an object"))?
            {
                if !value.is_null() {
                    object.insert(key.clone(), value.clone());
                }
            }
            return value.serialize(serializer);
        }
        let wire = match self {
            Step::Cli {
                args,
                timeout_ms,
                env,
            } => StepWire::Cli {
                args: args.clone(),
                timeout_ms: *timeout_ms,
                env: env.clone(),
            },
            Step::Executable {
                program,
                args,
                timeout_ms,
                env,
            } => StepWire::Executable {
                program: program.clone(),
                args: args.clone(),
                timeout_ms: *timeout_ms,
                env: env.clone(),
            },
            Step::GitSetup {
                timeout_ms,
                checkout_untracked,
            } => StepWire::GitSetup {
                timeout_ms: *timeout_ms,
                checkout_untracked: *checkout_untracked,
            },
            Step::GitInspect { timeout_ms } => StepWire::GitInspect {
                timeout_ms: *timeout_ms,
            },
            Step::CliStart { handle, args, env } => StepWire::CliStart {
                handle: handle.clone(),
                args: args.clone(),
                env: env.clone(),
            },
            Step::CliSignal {
                handle,
                signal,
                timeout_ms,
                ready_file,
            } => StepWire::CliSignal {
                handle: handle.clone(),
                signal: signal.clone(),
                timeout_ms: *timeout_ms,
                ready_file: ready_file.clone(),
            },
            Step::CliWait { handle, timeout_ms } => StepWire::CliWait {
                handle: handle.clone(),
                timeout_ms: *timeout_ms,
            },
            Step::BoundedRun {
                args,
                env,
                duration_ms,
                signal,
                timeout_ms,
            } => StepWire::BoundedRun {
                args: args.clone(),
                env: env.clone(),
                duration_ms: *duration_ms,
                signal: signal.clone(),
                timeout_ms: *timeout_ms,
            },
            Step::DaemonStart {
                args,
                env,
                timeout_ms,
                ready_file,
                port,
                ready_port,
            } => StepWire::DaemonStart {
                args: args.clone(),
                env: env.clone(),
                timeout_ms: *timeout_ms,
                ready_file: ready_file.clone(),
                port: *port,
                ready_port: ready_port.clone(),
            },
            Step::Http {
                method,
                url,
                body,
                headers,
                timeout_ms,
            } => StepWire::Http {
                method: method.clone(),
                url: url.clone(),
                body: body.clone(),
                headers: headers.clone(),
                timeout_ms: *timeout_ms,
            },
            Step::HttpStream {
                url,
                headers,
                timeout_ms,
                max_events,
            } => StepWire::HttpStream {
                url: url.clone(),
                headers: headers.clone(),
                timeout_ms: *timeout_ms,
                max_events: *max_events,
            },
            Step::Shutdown {
                signal,
                timeout_ms,
                port,
            } => StepWire::Shutdown {
                signal: signal.clone(),
                timeout_ms: *timeout_ms,
                port: port.clone(),
            },
            Step::GraphQl {
                url,
                query,
                timeout_ms,
            } => StepWire::GraphQl {
                url: url.clone(),
                query: query.clone(),
                timeout_ms: *timeout_ms,
            },
            Step::Signal { signal, timeout_ms } => StepWire::Signal {
                signal: signal.clone(),
                timeout_ms: *timeout_ms,
            },
            Step::Restart { timeout_ms } => StepWire::Restart {
                timeout_ms: *timeout_ms,
            },
            Step::Wait { timeout_ms } => StepWire::Wait {
                timeout_ms: *timeout_ms,
            },
            Step::FsSnapshot {
                root,
                exclude,
                paths,
                timeout_ms,
            } => StepWire::FsSnapshot {
                root: root.clone(),
                exclude: exclude.clone(),
                paths: paths.clone(),
                timeout_ms: *timeout_ms,
            },
            Step::Configured { .. } => return Err(S::Error::custom("nested configured step")),
        };
        wire.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for Step {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error as _;
        let mut value = serde_json::Value::deserialize(deserializer)?;
        let map = value
            .as_object_mut()
            .ok_or_else(|| D::Error::custom("step must be an object"))?;
        let mut opts = serde_json::Map::new();
        for key in [
            "name",
            "difference",
            "args_noko",
            "args_riela",
            "env_noko",
            "env_riela",
        ] {
            if let Some(v) = map.remove(key) {
                opts.insert(key.to_owned(), v);
            }
        }
        let wire: StepWire = serde_json::from_value(value).map_err(D::Error::custom)?;
        let step = match wire {
            StepWire::Cli {
                args,
                timeout_ms,
                env,
            } => Step::Cli {
                args,
                timeout_ms,
                env,
            },
            StepWire::Executable {
                program,
                args,
                timeout_ms,
                env,
            } => Step::Executable {
                program,
                args,
                timeout_ms,
                env,
            },
            StepWire::GitSetup {
                timeout_ms,
                checkout_untracked,
            } => Step::GitSetup {
                timeout_ms,
                checkout_untracked,
            },
            StepWire::GitInspect { timeout_ms } => Step::GitInspect { timeout_ms },
            StepWire::CliStart { handle, args, env } => Step::CliStart { handle, args, env },
            StepWire::CliSignal {
                handle,
                signal,
                timeout_ms,
                ready_file,
            } => Step::CliSignal {
                handle,
                signal,
                timeout_ms,
                ready_file,
            },
            StepWire::CliWait { handle, timeout_ms } => Step::CliWait { handle, timeout_ms },
            StepWire::BoundedRun {
                args,
                env,
                duration_ms,
                signal,
                timeout_ms,
            } => Step::BoundedRun {
                args,
                env,
                duration_ms,
                signal,
                timeout_ms,
            },
            StepWire::DaemonStart {
                args,
                env,
                timeout_ms,
                ready_file,
                port,
                ready_port,
            } => Step::DaemonStart {
                args,
                env,
                timeout_ms,
                ready_file,
                port,
                ready_port,
            },
            StepWire::Http {
                method,
                url,
                body,
                headers,
                timeout_ms,
            } => Step::Http {
                method,
                url,
                body,
                headers,
                timeout_ms,
            },
            StepWire::HttpStream {
                url,
                headers,
                timeout_ms,
                max_events,
            } => Step::HttpStream {
                url,
                headers,
                timeout_ms,
                max_events,
            },
            StepWire::Shutdown {
                signal,
                timeout_ms,
                port,
            } => Step::Shutdown {
                signal,
                timeout_ms,
                port,
            },
            StepWire::GraphQl {
                url,
                query,
                timeout_ms,
            } => Step::GraphQl {
                url,
                query,
                timeout_ms,
            },
            StepWire::Signal { signal, timeout_ms } => Step::Signal { signal, timeout_ms },
            StepWire::Restart { timeout_ms } => Step::Restart { timeout_ms },
            StepWire::Wait { timeout_ms } => Step::Wait { timeout_ms },
            StepWire::FsSnapshot {
                root,
                exclude,
                paths,
                timeout_ms,
            } => Step::FsSnapshot {
                root,
                exclude,
                paths,
                timeout_ms,
            },
        };
        if opts.is_empty() {
            return Ok(step);
        }
        let options: StepOptions = serde_json::from_value(opts.into()).map_err(D::Error::custom)?;
        if (options.args_noko.is_some()
            || options.args_riela.is_some()
            || options.env_noko.is_some()
            || options.env_riela.is_some())
            && options.difference.as_deref().is_none_or(str::is_empty)
        {
            return Err(D::Error::custom("step overrides require difference"));
        }
        Ok(Step::Configured {
            step: Box::new(step),
            options,
        })
    }
}

/// A field-specific normalization rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Normalization {
    pub path: String,
    pub rule: String,
}
/// A projection-specific comparison rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ComparisonRule {
    pub projection: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub projection_riela: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub projection_noko: Option<String>,
    pub rule: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub before_step: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after_step: Option<usize>,
}

/// An ordered parity scenario.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ParityCase {
    pub id: CaseId,
    pub products: Vec<String>,
    /// Executable contract for an upstream-absent Noko-only case.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_noko: Option<super::ExpectedNoko>,
    pub netguard: Netguard,
    /// Fixture directory relative to testdata/parity.
    #[serde(default)]
    pub fixture: Option<String>,
    /// Fixture-relative directories that must be private regardless of checkout umask.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub private_fixture_dirs: Vec<String>,
    /// Environment variables supplied to the product.
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    /// Named loopback ports reserved for interpolation.
    #[serde(default)]
    pub ports: Vec<String>,
    /// Synthetic ACP agent script, installed for both agent shapes.
    #[serde(default)]
    pub agent_script: Option<crate::mocks::acp_agent::AcpScript>,
    pub steps: Vec<Step>,
    /// Pinned companion binaries required by this case.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub companions: Vec<String>,
    pub mocks: Vec<String>,
    #[serde(default)]
    pub http_mocks: Vec<crate::mocks::declared::MockSpec>,
    pub normalize: Vec<Normalization>,
    pub compare: Vec<ComparisonRule>,
}

#[cfg(test)]
mod step_options_tests {
    use super::*;
    #[test]
    fn overrides_require_a_difference() {
        let text = r#"{"kind":"cli","args":[],"timeout_ms":1000,"args_noko":["different"]}"#;
        assert!(serde_json::from_str::<Step>(text).is_err());
        let text = r#"{"kind":"cli","name":"create","args":[],"timeout_ms":1000,"args_noko":["different"],"difference":"DIFF-EXAMPLE"}"#;
        let step: Step = serde_json::from_str(text).unwrap();
        assert!(matches!(step, Step::Configured { .. }));
        let serialized = serde_json::to_value(&step).unwrap();
        assert_eq!(serialized["kind"], "cli");
        assert_eq!(serialized["name"], "create");
        assert_eq!(serde_json::from_value::<Step>(serialized).unwrap(), step);
    }
}
