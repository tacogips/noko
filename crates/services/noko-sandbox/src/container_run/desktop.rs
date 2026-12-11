//! The mountless launch route: Docker on macOS, and Docker or Podman on Linux
//! for workflow nodes without a host mount broker.
//!
//! The engine may run in a virtual machine or behind a selected socket, so bind
//! sources cannot be pinned. This route therefore shares no host path: it
//! refuses policies that ask for one, and writable locations are discarded
//! in-memory filesystems.

use std::{
    io::{Seek, Write},
    os::{fd::OwnedFd, unix::fs::MetadataExt},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use noko_procrun::{CommandSpec, ProcessResources, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

use super::{ContainerLimits, OciRunError, UnverifiedContainer, blocked, command};

mod bundle;
use crate::{
    ContainerRuntime, HostPaths, ResolvedContainer, SandboxError, SandboxIpcProfile, SandboxPolicy,
    ValidatedPolicy, validate_sandbox_policy,
};

const HOST_DOCKER: &str = "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}";
const HOST_PODMAN: &str = "{{.Host.OS}} {{.Host.CgroupsVersion}} {{range .Host.CgroupControllers}}{{.}} {{end}}\n{{.Store.GraphRoot}}";
// Docker may omit Config.Volumes entirely when the image declares none.
const IMAGE_DOCKER: &str =
    r#"{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}"#;
const IMAGE_PODMAN: &str = "{{.ID}} {{.Os}}";

/// One admitted engine client and the endpoint it addresses.
struct Engine {
    runtime: ContainerRuntime,
    binary: PathBuf,
    endpoint: Option<String>,
    /// An empty private Docker configuration directory, so that the client
    /// reads no user configuration and prints no warning on node stderr.
    config: Option<ClientConfig>,
    owner_home: PathBuf,
}

struct ClientConfig(PathBuf);

impl ClientConfig {
    fn create(state: &Path) -> Result<Self, SandboxError> {
        use std::os::unix::fs::DirBuilderExt;
        let path = state.join(format!(".engine-config-{}", random_hex()?));
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .map_err(|_| blocked("container client configuration is unavailable"))?;
        Ok(Self(path))
    }
}

impl Drop for ClientConfig {
    fn drop(&mut self) {
        // The client writes nothing here; a non-empty directory is left alone.
        let _ = std::fs::remove_dir(&self.0);
    }
}

impl Engine {
    /// The global arguments of every command sent to this engine.
    fn global(&self) -> Result<Vec<String>, SandboxError> {
        let mut args = crate::engine_arguments(self.runtime, self.endpoint.as_deref());
        if let Some(config) = &self.config {
            let path = config
                .0
                .to_str()
                .ok_or_else(|| blocked("invalid container state path"))?;
            args.push(format!("--config={path}"));
        }
        // The remote Podman client has no such option; its service decides.
        if self.runtime == ContainerRuntime::Podman && self.endpoint.is_none() {
            args.push("--default-mounts-file=/dev/null".into());
        }
        Ok(args)
    }

    fn client(&self, deadline: SystemTime) -> Result<CommandSpec, SandboxError> {
        let mut spec = CommandSpec::new(&self.binary);
        spec.args = self.global()?;
        spec.inherit_env = false;
        if self.runtime == ContainerRuntime::Podman {
            spec.env = podman_environment(&self.owner_home);
        }
        spec.deadline = Some(deadline.into());
        spec.output_limit = Some(16 * 1024);
        Ok(spec)
    }
}

fn podman_environment(owner_home: &Path) -> Vec<(String, String)> {
    vec![
        ("HOME".into(), owner_home.to_string_lossy().into_owned()),
        ("PATH".into(), "/usr/bin:/bin:/usr/sbin:/sbin".into()),
    ]
}

pub(super) async fn run(
    resolved: &ResolvedContainer,
    policy: &SandboxPolicy,
    host: &HostPaths,
    limits: ContainerLimits,
    mut spec: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, OciRunError> {
    if cancel.is_cancelled() {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    if policy.ipc != SandboxIpcProfile::GeneralCommand
        || !policy.read_paths.is_empty()
        || !policy.write_paths.is_empty()
        || !policy.credential_paths.is_empty()
    {
        return Err(blocked(if cfg!(target_os = "macos") {
            "Docker on macOS shares no host paths; use Apple Container"
        } else {
            "container nodes without a host broker share no host paths"
        })
        .into());
    }
    let limit = SystemTime::now()
        .checked_add(limits.timeout)
        .ok_or_else(|| blocked("invalid container deadline"))?;
    let deadline = spec
        .deadline
        .map(SystemTime::from)
        .map_or(limit, |requested| requested.min(limit));
    spec.deadline = Some(deadline.into());
    let admitted = validate_sandbox_policy(policy, host)?;
    command::validate_guest_program(&spec, &admitted)?;
    let runtime = resolved.runtime();
    let (info_format, image_format) = match runtime {
        ContainerRuntime::Docker => (HOST_DOCKER, IMAGE_DOCKER),
        ContainerRuntime::Podman => (HOST_PODMAN, IMAGE_PODMAN),
        ContainerRuntime::AppleContainer => return Err(blocked("unsupported OCI runtime").into()),
    };
    let binary = trusted_client(resolved.runner_path())?;
    check_free_space(&host.owner_home, limits.minimum_free_mib)?;
    let engine = Engine {
        runtime,
        binary,
        endpoint: resolved.endpoint().map(str::to_owned),
        config: (runtime == ContainerRuntime::Docker)
            .then(|| ClientConfig::create(&host.state_dir))
            .transpose()?,
        owner_home: host.owner_home.clone(),
    };

    let mut info = engine.client(deadline)?;
    info.args
        .extend(["info".into(), "--format".into(), info_format.into()]);
    let status = probe(info, runner, &cancel).await?;
    command::local_store(&status.stdout, runtime)
        .ok_or_else(|| blocked("local OCI engine cannot enforce the required resource limits"))?;
    let mut inspect = engine.client(deadline)?;
    inspect.args.extend([
        "image".into(),
        "inspect".into(),
        "--format".into(),
        image_format.into(),
        "--".into(),
        resolved.image().to_owned(),
    ]);
    let image = probe(inspect, runner, &cancel).await?;
    let image_id = command::local_image_id(&image.stdout, runtime)
        .ok_or_else(|| blocked("local OCI image is absent or declares unsupported mounts"))?;

    let volume = match resolved.guest().bundle.as_deref() {
        Some(files) => {
            Some(bundle::deliver(&engine, &image_id, files, runner, &cancel, deadline).await?)
        }
        None => None,
    };
    let outcome = launch_node(
        &engine,
        resolved,
        &admitted,
        limits,
        &image_id,
        volume.as_deref(),
        spec,
        runner,
        &cancel,
    )
    .await;
    if let Some(volume) = &volume {
        bundle::discard(&engine, volume, runner).await;
    }
    outcome
}

#[allow(clippy::too_many_arguments)]
async fn launch_node(
    engine: &Engine,
    resolved: &ResolvedContainer,
    admitted: &ValidatedPolicy,
    limits: ContainerLimits,
    image_id: &str,
    volume: Option<&str>,
    spec: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
) -> Result<RunResult, OciRunError> {
    let runtime = engine.runtime;
    let environment = environment_file(admitted)?;
    let name = format!("noko-{}", random_hex()?);
    let mut launch = command::unshared_command(
        spec,
        command::Launch {
            runtime,
            runner: &engine.binary,
            policy: admitted,
            limits,
            name: &name,
            image_id,
        },
        engine.global()?,
        engine.endpoint.is_some(),
        resolved.guest(),
        volume,
    )?;
    launch.extra_files.push(environment);
    if runtime == ContainerRuntime::Podman {
        launch.env = podman_environment(&engine.owner_home);
    }

    let outcome = match runner.run(launch, cancel.child_token()).await {
        Ok(result) if !result.signaled && result.exit_code != 125 && !result.truncated => {
            return Ok(result);
        }
        Ok(result) if !result.signaled && result.exit_code != 125 => Ok(result),
        Ok(_) => Err(blocked("OCI runtime could not establish container isolation").into()),
        Err(error) => Err(OciRunError::Process(error)),
    };
    // The client may have stopped before the engine removed its container.
    if !removed(engine, &name, runner).await {
        let pins = ProcessResources::named(Vec::new(), name.clone());
        return Err(OciRunError::Unverified(UnverifiedContainer { name, pins }));
    }
    outcome
}

/// An owner-controlled engine client. Installations commonly link into an
/// administrator-writable application directory, so the target is checked.
fn trusted_client(path: &Path) -> Result<PathBuf, SandboxError> {
    let refused = || blocked("selected OCI runner is not an owner-controlled executable");
    let target = path.canonicalize().map_err(|_| refused())?;
    let owner = noko_fsafe::current_euid();
    let meta = std::fs::metadata(&target).map_err(|_| refused())?;
    if !meta.is_file()
        || (meta.uid() != 0 && meta.uid() != owner)
        || meta.mode() & 0o111 == 0
        || meta.mode() & 0o6022 != 0
    {
        return Err(refused());
    }
    for parent in target.ancestors().skip(1) {
        let meta = std::fs::metadata(parent).map_err(|_| refused())?;
        let admin_group = meta.gid() == 0 || (cfg!(target_os = "macos") && meta.gid() == 80);
        if (meta.uid() != 0 && meta.uid() != owner)
            || meta.mode() & 0o002 != 0
            || (meta.mode() & 0o020 != 0 && !admin_group)
        {
            return Err(refused());
        }
    }
    Ok(target)
}

fn check_free_space(path: &Path, minimum_mib: u32) -> Result<(), SandboxError> {
    let stat =
        rustix::fs::statvfs(path).map_err(|_| blocked("cannot measure container storage"))?;
    if stat.f_bavail.saturating_mul(stat.f_frsize) < u64::from(minimum_mib) * 1024 * 1024 {
        return Err(blocked("insufficient free space for a container"));
    }
    Ok(())
}

async fn probe(
    spec: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
) -> Result<RunResult, OciRunError> {
    let output = runner
        .run(spec, cancel.clone())
        .await
        .map_err(OciRunError::Process)?;
    if output.exit_code != 0 || output.signaled || output.truncated {
        return Err(blocked("required local OCI metadata is unavailable").into());
    }
    Ok(output)
}

async fn removed(engine: &Engine, name: &str, runner: &dyn ProcessRunner) -> bool {
    let deadline = SystemTime::now() + Duration::from_secs(10);
    let (Ok(mut remove), Ok(mut query)) = (engine.client(deadline), engine.client(deadline)) else {
        return false;
    };
    remove
        .args
        .extend(super::removal_arguments(engine.runtime, name));
    let result = runner.run(remove, CancellationToken::new()).await;
    if result.is_ok_and(|output| !output.signaled && output.exit_code == 0) {
        return true;
    }
    query.args.extend(
        ["container", "ls", "--all", "--quiet", "--filter"]
            .iter()
            .map(|arg| (*arg).to_owned()),
    );
    query.args.push(format!("name={name}"));
    runner
        .run(query, CancellationToken::new())
        .await
        .is_ok_and(|output| {
            output.exit_code == 0
                && !output.signaled
                && !output.truncated
                && output.stdout.trim_ascii().is_empty()
        })
}

/// An unlinked private file holding the guest environment.
fn environment_file(policy: &ValidatedPolicy) -> Result<OwnedFd, SandboxError> {
    use std::os::unix::fs::OpenOptionsExt;
    let failed = |_| blocked("container environment is unavailable");
    let bytes = command::guest_environment(policy)?;
    let path = policy.state_dir().join(format!(".env-{}", random_hex()?));
    let mut file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .map_err(failed)?;
    std::fs::remove_file(&path).map_err(failed)?;
    file.write_all(&bytes).map_err(failed)?;
    file.rewind().map_err(failed)?;
    Ok(file.into())
}

fn random_hex() -> Result<String, SandboxError> {
    let mut bytes = [0_u8; 16];
    getrandom::fill(&mut bytes).map_err(|_| blocked("host randomness is unavailable"))?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

#[cfg(test)]
mod tests;
