//! Typed create intent and conservative effective configuration verification.
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub enum EngineProfile {
    Docker,
    PodmanCompat,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(in crate::mount_broker) struct CreateMount {
    pub source: String,
    pub target: String,
    pub read_only: bool,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(in crate::mount_broker) struct CreateSpec {
    pub image: String,
    pub user: String,
    pub mounts: Vec<CreateMount>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workload: Option<Workload>,
}

/// Immutable process configuration supplied by the trusted host.
#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Workload {
    pub(crate) argv: Vec<String>,
    pub(crate) env: Vec<String>,
    pub(crate) working_dir: String,
    pub(crate) memory_mib: u32,
    pub(crate) cpus: u8,
    pub(crate) pids: u16,
    #[serde(default)]
    pub(crate) stdin_len: Option<usize>,
    #[serde(skip)]
    pub(crate) stdin: Option<Vec<u8>>,
}
impl std::fmt::Debug for Workload {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Workload")
            .field("stdin_len", &self.stdin_len)
            .finish_non_exhaustive()
    }
}
impl Workload {
    /// Bind a previously admitted command, policy, and host resource ceilings.
    pub fn from_approved(
        command: &noko_procrun::CommandSpec,
        policy: &crate::ValidatedPolicy,
        limits: crate::ContainerLimits,
    ) -> Result<Self, crate::SandboxError> {
        limits.validate()?;
        if command
            .stdin
            .as_ref()
            .is_some_and(|input| input.len() as u64 > crate::MAX_STDIO_INPUT)
        {
            return Err(crate::SandboxError::PolicyBlocked(
                "OCI helper stdin is too large",
            ));
        }
        if policy.backend() != crate::SandboxBackend::Container
            || policy.network() != crate::NetworkPolicy::Denied
        {
            return Err(crate::SandboxError::PolicyBlocked(
                "unsupported OCI workload policy",
            ));
        }
        crate::container_run::command::validate_guest(command, policy)?;
        command
            .validate()
            .map_err(|_| crate::SandboxError::PolicyBlocked("invalid OCI command"))?;
        let working_dir = policy
            .working_dir()
            .to_str()
            .ok_or(crate::SandboxError::PolicyBlocked(
                "invalid OCI working directory",
            ))?
            .to_owned();
        let program = command
            .path
            .to_str()
            .ok_or(crate::SandboxError::PolicyBlocked(
                "invalid OCI executable path",
            ))?;
        let mut argv = vec![program.to_owned()];
        argv.extend(command.args.iter().cloned());
        let env = policy
            .environment()
            .iter()
            .collect::<std::collections::BTreeMap<_, _>>()
            .into_iter()
            .map(|(key, value)| format!("{key}={value}"))
            .collect();
        let workload = Self {
            argv,
            env,
            working_dir,
            memory_mib: limits.memory_mib,
            cpus: limits.cpus,
            pids: limits.pids,
            stdin_len: command.stdin.as_ref().map(Vec::len),
            stdin: command.stdin.clone(),
        };
        if !workload.valid() {
            return Err(crate::SandboxError::PolicyBlocked("invalid OCI workload"));
        }
        Ok(workload)
    }
    pub(in crate::mount_broker) fn valid(&self) -> bool {
        let Some(program) = self.argv.first() else {
            return false;
        };
        if self
            .stdin_len
            .is_some_and(|len| len as u64 > crate::MAX_STDIO_INPUT)
            || !std::path::Path::new(&self.working_dir).is_absolute()
            || self.working_dir.contains('\0')
            || !(64..=32768).contains(&self.memory_mib)
            || !(1..=32).contains(&self.cpus)
            || !(16..=4096).contains(&self.pids)
            || !std::path::Path::new(program).is_absolute()
            || self.argv.iter().any(|v| v.contains('\0'))
            || self
                .argv
                .iter()
                .chain(&self.env)
                .map(String::len)
                .sum::<usize>()
                > 64 * 1024
        {
            return false;
        }
        let mut keys = std::collections::HashSet::new();
        self.env.iter().all(|entry| {
            entry.split_once('=').is_some_and(|(key, value)| {
                !key.is_empty() && !key.contains('\0') && !value.contains('\0') && keys.insert(key)
            })
        })
    }
}
impl CreateSpec {
    pub(in crate::mount_broker) fn body(&self, attempt: &str, nonce: &str) -> Value {
        let mounts: Vec<_> = self.mounts.iter().map(|m| json!({"Type":"bind","Source":m.source,"Target":m.target,"ReadOnly":m.read_only})).collect();
        let mut body = json!({"Image":self.image,"User":self.user,"NetworkDisabled":true,
          "Labels":{"io.noko.d22.attempt":attempt,"io.noko.d22.nonce":nonce},
          "HostConfig":{"AutoRemove":false,"RestartPolicy":{"Name":"no"},"NetworkMode":"none","Privileged":false,"ReadonlyRootfs":true,"CapDrop":["ALL"],"SecurityOpt":["no-new-privileges"],"Mounts":mounts}});
        if let Some(workload) = &self.workload
            && let Some(program) = workload.argv.first()
        {
            body["Tty"] = json!(false);
            body["OpenStdin"] = json!(workload.stdin_len.is_some());
            body["StdinOnce"] = json!(workload.stdin_len.is_some());
            body["Entrypoint"] = json!([program]);
            body["Cmd"] = json!(&workload.argv[1..]);
            body["Env"] = json!(workload.env);
            body["WorkingDir"] = json!(workload.working_dir);
            let memory = u64::from(workload.memory_mib) * 1024 * 1024;
            body["HostConfig"]["Memory"] = json!(memory);
            body["HostConfig"]["MemorySwap"] = json!(memory);
            body["HostConfig"]["NanoCpus"] = json!(u64::from(workload.cpus) * 1_000_000_000);
            body["HostConfig"]["PidsLimit"] = json!(workload.pids);
        }
        body
    }
}

/// Every supported normalization is explicit; missing and differently shaped values fail.
pub(in crate::mount_broker) fn verify_effective(
    spec: &CreateSpec,
    attempt: &str,
    nonce: &str,
    name: &str,
    id: &str,
    value: &Value,
) -> bool {
    let eq = |p: &str, expected: Value| value.pointer(p) == Some(&expected);
    let empty = |p: &str| {
        value
            .pointer(p)
            .is_some_and(|v| v.is_null() || v.as_array().is_some_and(Vec::is_empty))
    };
    if !eq("/Id", json!(id))
        || !eq("/Name", json!(format!("/{name}")))
        || !eq("/Image", json!(spec.image))
        || !eq("/Config/Image", json!(spec.image))
        || !eq("/Config/User", json!(spec.user))
        || !eq("/Config/NetworkDisabled", json!(true))
        || !eq("/State/Status", json!("created"))
        || !eq("/HostConfig/Privileged", json!(false))
        || !eq("/HostConfig/AutoRemove", json!(false))
        || !eq("/HostConfig/ReadonlyRootfs", json!(true))
        || !eq("/HostConfig/NetworkMode", json!("none"))
        || !eq("/HostConfig/RestartPolicy/Name", json!("no"))
        || !eq("/HostConfig/CapDrop", json!(["ALL"]))
        || !eq("/HostConfig/SecurityOpt", json!(["no-new-privileges"]))
        || ![
            "CapAdd",
            "Binds",
            "VolumesFrom",
            "Devices",
            "DeviceRequests",
        ]
        .iter()
        .all(|f| empty(&format!("/HostConfig/{f}")))
        || !["PidMode", "UTSMode", "UsernsMode", "CgroupParent"]
            .iter()
            .all(|f| eq(&format!("/HostConfig/{f}"), json!("")))
        || !matches!(
            value.pointer("/HostConfig/IpcMode").and_then(Value::as_str),
            Some("private" | "shareable")
        )
        || !host_mounts_match(spec, attempt, nonce, value)
    {
        return false;
    }
    if let Some(workload) = &spec.workload {
        if !workload.valid() {
            return false;
        }
        let Some(program) = workload.argv.first() else {
            return false;
        };
        if !eq("/Config/Tty", json!(false))
            || !eq("/Config/OpenStdin", json!(workload.stdin_len.is_some()))
            || !eq("/Config/StdinOnce", json!(workload.stdin_len.is_some()))
            || !eq("/Config/Entrypoint", json!([program]))
            || !eq("/Config/Cmd", json!(&workload.argv[1..]))
            || !eq("/Config/Env", json!(workload.env))
            || !eq("/Config/WorkingDir", json!(workload.working_dir))
            || !eq(
                "/HostConfig/Memory",
                json!(u64::from(workload.memory_mib) * 1024 * 1024),
            )
            || !eq(
                "/HostConfig/MemorySwap",
                json!(u64::from(workload.memory_mib) * 1024 * 1024),
            )
            || !eq(
                "/HostConfig/NanoCpus",
                json!(u64::from(workload.cpus) * 1_000_000_000),
            )
            || !eq("/HostConfig/PidsLimit", json!(workload.pids))
            || !["CpuPeriod", "CpuQuota", "CpuShares"]
                .iter()
                .all(|f| eq(&format!("/HostConfig/{f}"), json!(0)))
            || !eq("/HostConfig/CpusetCpus", json!(""))
        {
            return false;
        }
    } else {
        return false;
    }
    let Some(labels) = value.pointer("/Config/Labels").and_then(Value::as_object) else {
        return false;
    };
    if labels.get("io.noko.d22.attempt").and_then(Value::as_str) != Some(attempt)
        || labels.get("io.noko.d22.nonce").and_then(Value::as_str) != Some(nonce)
        || labels.keys().any(|k| {
            k.starts_with("io.noko.") && k != "io.noko.d22.attempt" && k != "io.noko.d22.nonce"
        })
    {
        return false;
    }
    let Some(mounts) = value.get("Mounts").and_then(Value::as_array) else {
        return false;
    };
    mounts.len() == spec.mounts.len()
        && spec.mounts.iter().all(|m| {
            mounts
                .iter()
                .filter(|v| {
                    v.get("Type").and_then(Value::as_str) == Some("bind")
                        && v.get("Source").and_then(Value::as_str) == Some(m.source.as_str())
                        && v.get("Destination").and_then(Value::as_str) == Some(m.target.as_str())
                        && v.get("RW").and_then(Value::as_bool) == Some(!m.read_only)
                        && matches!(
                            v.get("Propagation").and_then(Value::as_str),
                            Some("" | "rprivate")
                        )
                })
                .count()
                == 1
        })
}

// Docker omits the false default on writable bind mounts in HostConfig. The
// effective mounts are checked separately, including their exact access rights.
fn host_mounts_match(spec: &CreateSpec, attempt: &str, nonce: &str, value: &Value) -> bool {
    let Some(mut observed) = value.pointer("/HostConfig/Mounts").cloned() else {
        return false;
    };
    let Some(mounts) = observed.as_array_mut() else {
        return false;
    };
    if mounts.len() != spec.mounts.len() {
        return false;
    }
    for (mount, expected) in mounts.iter_mut().zip(&spec.mounts) {
        if !expected.read_only
            && let Some(object) = mount.as_object_mut()
        {
            object.entry("ReadOnly").or_insert(json!(false));
        }
    }
    observed == spec.body(attempt, nonce)["HostConfig"]["Mounts"]
}
