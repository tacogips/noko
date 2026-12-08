use std::{
    collections::BTreeMap,
    path::{Component, Path, PathBuf},
};

use noko_fsafe::Identity;
use noko_procrun::CommandSpec;

use super::{ContainerLimits, blocked};
use crate::{ContainerRuntime, NetworkPolicy, SandboxError, ValidatedPolicy};

const MAX_OUTPUT_BYTES: u64 = 128 * 1024 * 1024;

pub(crate) struct Mount {
    pub path: PathBuf,
    pub identity: Identity,
    pub readonly: bool,
}

pub(crate) fn mounts(policy: &ValidatedPolicy) -> Result<Vec<Mount>, SandboxError> {
    let mut requested = BTreeMap::new();
    for path in policy.read_paths() {
        requested.insert(path.as_path(), (true, false));
    }
    for path in policy.write_paths() {
        requested.insert(path.as_path(), (false, false));
    }
    for path in policy.credential_paths() {
        requested.insert(path.as_path(), (true, true));
    }
    if let Some(socket) = policy.plugin_socket() {
        // Read-only filesystem mount preserves AF_UNIX connect semantics.
        requested.insert(socket, (true, true));
    }
    let mut mounts: Vec<Mount> = Vec::new();
    for (path, (readonly, exact)) in requested {
        if !valid_destination(path) {
            return Err(blocked("mount conflicts with the OCI runtime filesystem"));
        }
        let identity = policy
            .mount_identity(path)
            .ok_or_else(|| blocked("OCI mount is unavailable"))?;
        if let Some(parent) = mounts.iter().find(|mount| path.starts_with(&mount.path)) {
            if exact || (!readonly && parent.readonly) {
                return Err(blocked(
                    "declare exact OCI mounts outside independently mounted ancestors",
                ));
            }
            continue;
        }
        mounts.push(Mount {
            path: path.to_owned(),
            identity,
            readonly,
        });
    }
    Ok(mounts)
}

pub(super) fn valid_destination(path: &Path) -> bool {
    let Some(text) = path.to_str() else {
        return false;
    };
    path.is_absolute()
        && path != Path::new("/")
        && ![",", "\"", "\n", "\r", "\0"]
            .iter()
            .any(|separator| text.contains(separator))
        && [
            "/proc",
            "/sys",
            "/dev",
            "/run/docker.sock",
            "/var/run/docker.sock",
            "/run/podman",
        ]
        .iter()
        .all(|reserved| {
            let reserved = Path::new(reserved);
            !path.starts_with(reserved) && !reserved.starts_with(path)
        })
}

pub(super) fn guest_environment(policy: &ValidatedPolicy) -> Result<Vec<u8>, SandboxError> {
    let mut bytes = Vec::new();
    for (key, value) in policy.environment().iter().collect::<BTreeMap<_, _>>() {
        if value.contains(['\r', '\n']) || key.len() + value.len() > 64 * 1024 {
            return Err(blocked("OCI environment exceeds the supported line format"));
        }
        bytes.extend(key.as_bytes());
        bytes.push(b'=');
        bytes.extend(value.as_bytes());
        bytes.push(b'\n');
        if bytes.len() > 256 * 1024 {
            return Err(blocked("OCI environment is too large"));
        }
    }
    Ok(bytes)
}

pub(super) fn prefix(runtime: ContainerRuntime) -> Vec<String> {
    match runtime {
        ContainerRuntime::Docker => vec![
            "--host=unix:///var/run/docker.sock".into(),
            "--config=/dev/null".into(),
        ],
        ContainerRuntime::Podman => vec![
            "--remote=false".into(),
            "--default-mounts-file=/dev/null".into(),
        ],
        ContainerRuntime::AppleContainer => Vec::new(),
    }
}

pub(crate) fn validate_guest(
    command: &CommandSpec,
    policy: &ValidatedPolicy,
) -> Result<(), SandboxError> {
    if !command.path.is_absolute()
        || command
            .path
            .components()
            .any(|part| part == Component::ParentDir)
    {
        return Err(blocked("OCI executable must be an absolute guest path"));
    }
    if command.path.to_str().is_none() {
        return Err(blocked("invalid OCI executable path"));
    }
    if command
        .dir
        .as_ref()
        .is_some_and(|dir| dir != policy.working_dir())
    {
        return Err(blocked(
            "child working directory conflicts with sandbox policy",
        ));
    }
    #[cfg(unix)]
    if !command.extra_files.is_empty() {
        return Err(blocked(
            "OCI command cannot accept caller-provided descriptors",
        ));
    }
    Ok(())
}

pub(super) struct Launch<'a> {
    pub runtime: ContainerRuntime,
    pub runner: &'a Path,
    pub policy: &'a ValidatedPolicy,
    pub limits: ContainerLimits,
    pub name: &'a str,
    pub image_id: &'a str,
}

fn run_flags(runtime: ContainerRuntime, limits: ContainerLimits, name: &str) -> Vec<String> {
    let mut args = prefix(runtime);
    args.extend([
        "run".into(),
        "--rm".into(),
        "--pull=never".into(),
        "--read-only".into(),
        "--privileged=false".into(),
        "--cap-drop=ALL".into(),
        "--security-opt=no-new-privileges".into(),
        "--no-healthcheck".into(),
        "--restart=no".into(),
        "--log-driver=none".into(),
        format!("--name={name}"),
        format!("--cpus={}", limits.cpus),
        format!("--memory={}m", limits.memory_mib),
        format!("--memory-swap={}m", limits.memory_mib),
        format!("--pids-limit={}", limits.pids),
        "--env-file=/proc/self/fd/3".into(),
    ]);
    args
}

fn podman_flags(args: &mut Vec<String>, runtime: ContainerRuntime, limits: ContainerLimits) {
    if runtime == ContainerRuntime::Podman {
        args.extend([
            "--image-volume=ignore".into(),
            "--read-only-tmpfs=false".into(),
            "--http-proxy=false".into(),
            "--env-host=false".into(),
            "--systemd=false".into(),
            "--cgroups=enabled".into(),
            format!("--timeout={}", limits.timeout.as_secs()),
        ]);
    }
}

pub(super) fn command(
    mut command: CommandSpec,
    launch: Launch<'_>,
    pinned_mounts: impl IntoIterator<Item = (Mount, String)>,
) -> Result<CommandSpec, SandboxError> {
    let Launch {
        runtime,
        runner,
        policy,
        limits,
        name,
        image_id,
    } = launch;
    super::require_local(runtime, true)?;
    validate_guest(&command, policy)?;
    let guest = command
        .path
        .to_str()
        .ok_or_else(|| blocked("invalid OCI executable path"))?;
    let mut args = run_flags(runtime, limits, name);
    args.extend([
        format!("--workdir={}", policy.working_dir().display()),
        format!("--entrypoint={guest}"),
    ]);
    if command.stdin.is_some() {
        args.push("--interactive".into());
    }
    args.push(
        match (runtime, policy.network()) {
            (_, NetworkPolicy::Denied) => "--network=none",
            (ContainerRuntime::Docker, NetworkPolicy::EgressAllowed) => "--network=bridge",
            (ContainerRuntime::Podman, NetworkPolicy::EgressAllowed) => "--network=private",
            (ContainerRuntime::AppleContainer, NetworkPolicy::EgressAllowed) => {
                return Err(blocked("unsupported OCI runtime"));
            }
        }
        .into(),
    );
    podman_flags(&mut args, runtime, limits);
    for (mount, source) in pinned_mounts {
        let recursion = match runtime {
            ContainerRuntime::Docker => "bind-recursive=disabled",
            ContainerRuntime::Podman => "bind-nonrecursive",
            ContainerRuntime::AppleContainer => return Err(blocked("unsupported OCI runtime")),
        };
        let readonly = if mount.readonly { ",readonly" } else { "" };
        args.push(format!(
            "--mount=type=bind,src={source},dst={},bind-propagation=private,{recursion}{readonly}",
            mount.path.display(),
        ));
    }
    args.extend(["--".into(), image_id.into()]);
    args.append(&mut command.args);
    command.path = runner.to_owned();
    command.args = args;
    command.dir = None;
    command.env.clear();
    command.unset_env.clear();
    command.inherit_env = false;
    command.output_limit = Some(
        command
            .output_limit
            .map_or(MAX_OUTPUT_BYTES, |limit| limit.min(MAX_OUTPUT_BYTES)),
    );
    command
        .validate()
        .map_err(|_| blocked("invalid OCI command"))?;
    Ok(command)
}

/// Arguments that list exactly the container called `name`.
///
/// Engines treat a name filter as an unanchored regular expression. Docker
/// matches names with their leading slash. Podman names have none, and a Podman
/// filter that expected one could never match, which would report a surviving
/// container as removed.
pub(super) fn removal_query(runtime: ContainerRuntime, name: &str) -> [String; 6] {
    let mut pattern = String::new();
    for character in name.chars() {
        if r"\.+*?()|[]{}^$".contains(character) {
            pattern.push('\\');
        }
        pattern.push(character);
    }
    let slash = if runtime == ContainerRuntime::Docker {
        "/"
    } else {
        ""
    };
    [
        "container".into(),
        "ls".into(),
        "--all".into(),
        "--quiet".into(),
        "--filter".into(),
        format!("name=^{slash}{pattern}$"),
    ]
}

pub(super) fn local_image_id(output: &[u8], runtime: ContainerRuntime) -> Option<String> {
    let mut fields = std::str::from_utf8(output).ok()?.split_ascii_whitespace();
    let raw = fields.next()?;
    let id = raw.strip_prefix("sha256:").unwrap_or(raw);
    if id.len() != 64
        || !id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        || fields.next()? != "linux"
    {
        return None;
    }
    // Docker honors image-declared writable volumes even with --read-only.
    if runtime == ContainerRuntime::Docker && fields.next()? != "0" {
        return None;
    }
    if fields.next().is_some() {
        return None;
    }
    Some(if runtime == ContainerRuntime::Docker {
        format!("sha256:{id}")
    } else {
        id.to_owned()
    })
}

pub(super) fn local_store(output: &[u8], runtime: ContainerRuntime) -> Option<PathBuf> {
    let mut lines = std::str::from_utf8(output).ok()?.lines();
    let limits = lines.next()?.split_ascii_whitespace().collect::<Vec<_>>();
    let store = PathBuf::from(lines.next()?);
    if lines.next().is_some() || !crate::container::valid_runner_path(&store) {
        return None;
    }
    let supported = match runtime {
        ContainerRuntime::Docker => limits == ["linux", "true", "true", "true", "true"],
        ContainerRuntime::Podman => {
            limits.get(..2) == Some(&["linux", "v2"])
                && ["cpu", "memory", "pids"]
                    .into_iter()
                    .all(|flag| limits[2..].contains(&flag))
        }
        ContainerRuntime::AppleContainer => false,
    };
    supported.then_some(store)
}

pub(super) fn tool_command(
    invocation: super::tool::ToolInvocation,
    runtime: ContainerRuntime,
    runner: &Path,
    limits: ContainerLimits,
    name: &str,
    image_id: &str,
    mounts: Vec<(PathBuf, String)>,
) -> Result<CommandSpec, SandboxError> {
    super::require_local(runtime, true)?;
    let mut spec = CommandSpec::new(runner);
    let mut args = run_flags(runtime, limits, name);
    args.extend([
        "--network=none".into(),
        "--user=65534:65534".into(),
        "--workdir=/".into(),
        format!("--entrypoint={}", invocation.program.display()),
    ]);
    podman_flags(&mut args, runtime, limits);
    for (path, source) in mounts {
        let recursion = if runtime == ContainerRuntime::Docker {
            "bind-recursive=disabled"
        } else {
            "bind-nonrecursive"
        };
        args.push(format!(
            "--mount=type=bind,src={source},dst={},bind-propagation=private,{recursion},readonly",
            path.display()
        ));
    }
    args.extend(["--".into(), image_id.into()]);
    args.extend(invocation.args);
    spec.args = args;
    spec.inherit_env = false;
    spec.stdout_limit = Some(invocation.stdout_limit);
    spec.stderr_limit = Some(invocation.stderr_limit);
    spec.output_limit = Some(
        invocation
            .stdout_limit
            .saturating_add(invocation.stderr_limit)
            .min(MAX_OUTPUT_BYTES),
    );
    spec.deadline = Some(invocation.deadline.into());
    spec.validate()
        .map_err(|_| blocked("invalid OCI command"))?;
    Ok(spec)
}
