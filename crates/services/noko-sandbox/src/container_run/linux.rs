mod rootless;

use std::{
    fs::{self, File},
    io::{Seek, Write},
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::fs::MetadataExt,
    },
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};

use noko_fsafe::{Container, FileKind, FsafeError, Identity, OwnerCheck, Root, current_euid};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use rustix::fs::{
    CWD, FileType, MemfdFlags, Mode, OFlags, ResolveFlags, SealFlags, fcntl_add_seals, fstat,
    memfd_create, openat2, statvfs,
};
use tokio_util::sync::CancellationToken;

use super::{ContainerLimits, OciRunError, blocked, command};
use crate::{
    ContainerRuntime, HostPaths, ResolvedContainer, SandboxError, SandboxPolicy, ValidatedPolicy,
    validate_sandbox_policy,
};

// Docker may omit Config.Volumes entirely when the image declares none.
const IMAGE_DOCKER: &str =
    r#"{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}"#;
const IMAGE_PODMAN: &str = "{{.ID}} {{.Os}}";
const HOST_DOCKER: &str = "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}";
const HOST_PODMAN: &str = "{{.Host.OS}} {{.Host.CgroupsVersion}} {{range .Host.CgroupControllers}}{{.}} {{end}}\n{{.Store.GraphRoot}}";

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
    let requested_deadline = spec.deadline;
    spec.deadline = deadline(limits.timeout);
    if let Some(requested) = requested_deadline {
        spec.deadline = Some(
            spec.deadline
                .map_or(requested, |limit| requested.min(limit)),
        );
    }
    let admitted = validate_sandbox_policy(policy, host)?;
    command::validate_guest(&spec, &admitted)?;
    let runtime = resolved.runtime();
    let runtime_binary = trusted_executable(resolved.runner_path())?;
    let state_identity = admitted
        .mount_identity(admitted.state_dir())
        .ok_or_else(|| blocked("OCI state directory was not admitted"))?;
    let state_pin = pin_mount(admitted.state_dir(), state_identity)?;
    let state_source = fd_source(&state_pin);
    let private = private_directories(&admitted, Path::new(&state_source))?;
    let renewed = validate_sandbox_policy(policy, host)?;
    require_same_mount_authority(&admitted, &renewed, &private)?;
    let admitted = renewed;
    let environment = command::guest_environment(&admitted)?;
    let mounts = command::mounts(&admitted)?;
    let mut pins = Vec::with_capacity(mounts.len());
    let mut mount_args = Vec::with_capacity(mounts.len());
    for mount in mounts {
        let pin = pin_mount(&mount.path, mount.identity)?;
        let source = fd_source(&pin);
        pins.push(pin);
        mount_args.push((mount, source));
    }

    let (runtime_binary, image_id) = prepare_engine(
        resolved,
        &runtime_binary,
        host,
        limits,
        spec.deadline.map(Into::into),
        runner,
        &cancel,
        None,
    )
    .await?;

    let id = temporary_name(Path::new(&state_source))?;
    let env_fd = environment_fd(&environment)?;
    let mut command = command::command(
        spec,
        command::Launch {
            runtime,
            runner: &runtime_binary,
            policy: &admitted,
            limits,
            name: &id,
            image_id: &image_id,
        },
        mount_args,
    )?;
    command.extra_files.push(env_fd);
    if runtime == ContainerRuntime::Podman {
        add_podman_home(&mut command, host);
    }
    settle(
        id,
        runtime,
        &runtime_binary,
        host,
        command,
        pins,
        runner,
        cancel,
        None,
        &[],
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn prepare_engine(
    resolved: &ResolvedContainer,
    runtime_binary: &Path,
    host: &HostPaths,
    limits: ContainerLimits,
    deadline: Option<SystemTime>,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
    docker_host: Option<&str>,
) -> Result<(PathBuf, String), OciRunError> {
    let runtime = resolved.runtime();
    let mut info = client(runtime_binary, runtime, host, docker_host);
    info.deadline = deadline.map(Into::into);
    let (info_format, image_format) = match runtime {
        ContainerRuntime::Docker => (HOST_DOCKER, IMAGE_DOCKER),
        ContainerRuntime::Podman => (HOST_PODMAN, IMAGE_PODMAN),
        ContainerRuntime::AppleContainer => return Err(blocked("unsupported OCI runtime").into()),
    };
    info.args
        .extend(["info".into(), "--format".into(), info_format.into()]);
    let host_status = probe(info, runner, cancel).await?;
    let store = command::local_store(&host_status.stdout, runtime)
        .ok_or_else(|| blocked("local OCI engine cannot enforce the required resource limits"))?;
    check_free_space(&store, limits.minimum_free_mib)?;

    let mut inspect = client(runtime_binary, runtime, host, docker_host);
    inspect.deadline = deadline.map(Into::into);
    inspect.args.extend([
        "image".into(),
        "inspect".into(),
        "--format".into(),
        image_format.into(),
        "--".into(),
        resolved.image().to_owned(),
    ]);
    let image = probe(inspect, runner, cancel).await?;
    let image_id = command::local_image_id(&image.stdout, runtime)
        .ok_or_else(|| blocked("local OCI image is absent or declares unsupported mounts"))?;

    Ok((runtime_binary.to_owned(), image_id))
}

#[allow(clippy::too_many_arguments)]
async fn settle(
    id: String,
    runtime: ContainerRuntime,
    runtime_binary: &Path,
    host: &HostPaths,
    command: CommandSpec,
    pins: Vec<OwnedFd>,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    docker_host: Option<&str>,
    tool_sources: &[(PathBuf, Identity)],
) -> Result<RunResult, OciRunError> {
    let pins = noko_procrun::ProcessResources::named(pins, id.clone());
    runner.retain_resources(pins.clone());
    let child_cancel = cancel.child_token();
    let run_future = runner.run(command, child_cancel.clone());
    tokio::pin!(run_future);
    let mut changed = false;
    let run = loop {
        tokio::select! {
            result = &mut run_future => break result,
            _ = tokio::time::sleep(Duration::from_millis(20)) => {
                if tool_sources.iter().any(|(path, identity)| verify_tool_source(path, *identity).is_err()) {
                    changed = true;
                    child_cancel.cancel();
                }
            }
        }
    };
    changed |= tool_sources
        .iter()
        .any(|(path, identity)| verify_tool_source(path, *identity).is_err());
    let outcome = match run {
        Ok(result)
            if !changed && !result.signaled && result.exit_code != 125 && !result.truncated =>
        {
            runner.release_resources(&pins);
            return Ok(result);
        }
        Ok(result) if !result.signaled && result.exit_code != 125 => Ok(result),
        Ok(_) => Err(blocked("OCI runtime could not establish container isolation").into()),
        Err(error) => Err(process_error(error)),
    };
    // The host process may fail before the runtime removes its container.
    // Retain every source descriptor until that daemon-side cleanup has ended.
    let removed = remove(&id, runtime, runtime_binary, host, runner, docker_host).await;
    if removed.is_ok() {
        runner.release_resources(&pins);
    }
    super::cleanup_outcome(removed, id, pins)?;
    if changed {
        return Err(blocked("tool bind source changed during execution").into());
    }
    outcome
}

fn process_error(error: ProcrunError) -> OciRunError {
    match error {
        ProcrunError::Launch(_) => blocked("could not launch the approved OCI engine").into(),
        error => OciRunError::Process(error),
    }
}

fn deadline<T: From<SystemTime>>(duration: Duration) -> Option<T> {
    SystemTime::now().checked_add(duration).map(Into::into)
}

fn client(
    path: &Path,
    runtime: ContainerRuntime,
    host: &HostPaths,
    docker_host: Option<&str>,
) -> CommandSpec {
    let mut command = CommandSpec::new(path);
    command.args = command::prefix(runtime);
    command.inherit_env = false;
    command.output_limit = Some(16 * 1024);
    add_docker_host(&mut command, runtime, docker_host);
    if runtime == ContainerRuntime::Podman {
        add_podman_home(&mut command, host);
    }
    command
}

fn add_docker_host(
    command: &mut CommandSpec,
    runtime: ContainerRuntime,
    docker_host: Option<&str>,
) {
    if runtime == ContainerRuntime::Docker
        && let Some(value) = docker_host
    {
        if let Some(host) = command
            .args
            .iter_mut()
            .find(|arg| arg.starts_with("--host="))
        {
            *host = format!("--host={value}");
        }
        command.env.push(("DOCKER_HOST".into(), value.into()));
    }
}

fn add_podman_home(command: &mut CommandSpec, host: &HostPaths) {
    command.env.push((
        "HOME".into(),
        host.owner_home.to_string_lossy().into_owned(),
    ));
    command
        .env
        .push(("PATH".into(), "/usr/bin:/bin:/usr/sbin:/sbin".into()));
}

async fn probe(
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: &CancellationToken,
) -> Result<RunResult, OciRunError> {
    let output = runner
        .run(command, cancel.clone())
        .await
        .map_err(process_error)?;
    if output.exit_code != 0 || output.signaled || output.truncated {
        return Err(blocked("required local OCI metadata is unavailable").into());
    }
    Ok(output)
}

async fn remove(
    id: &str,
    runtime: ContainerRuntime,
    path: &Path,
    host: &HostPaths,
    runner: &dyn ProcessRunner,
    docker_host: Option<&str>,
) -> Result<(), OciRunError> {
    let mut command = client(path, runtime, host, docker_host);
    command.deadline = deadline(Duration::from_secs(5));
    command.args.extend(super::removal_arguments(runtime, id));
    let removal = runner.run(command, CancellationToken::new()).await;
    if removal.is_ok_and(|output| !output.signaled && output.exit_code == 0) {
        return Ok(());
    }
    let mut query = client(path, runtime, host, docker_host);
    query.deadline = deadline(Duration::from_secs(5));
    query.args.extend([
        "container".into(),
        "ls".into(),
        "--all".into(),
        "--quiet".into(),
        "--filter".into(),
        format!("name={id}"),
    ]);
    let result = runner.run(query, CancellationToken::new()).await;
    if result.is_ok_and(|output| {
        output.exit_code == 0
            && !output.signaled
            && !output.truncated
            && output.stdout.trim_ascii().is_empty()
    }) {
        Ok(())
    } else {
        Err(OciRunError::Cleanup)
    }
}

fn trusted_executable(path: &Path) -> Result<PathBuf, SandboxError> {
    let current_owner = current_euid();
    let trusted = |uid| uid == 0 || uid == current_owner;
    let admitted = fs::symlink_metadata(path).is_ok_and(|meta| {
        meta.is_file()
            && trusted(meta.uid())
            && meta.mode() & 0o111 != 0
            && meta.mode() & 0o6022 == 0
    });
    if !admitted
        || !path.ancestors().skip(1).all(|parent| {
            fs::symlink_metadata(parent)
                .is_ok_and(|meta| meta.is_dir() && trusted(meta.uid()) && meta.mode() & 0o022 == 0)
        })
    {
        return Err(blocked(
            "selected OCI runner is not an owner-controlled executable",
        ));
    }
    Ok(path.to_owned())
}

fn fd_source(pin: &OwnedFd) -> String {
    format!("/proc/{}/fd/{}", std::process::id(), pin.as_raw_fd())
}

fn pin_mount(path: &Path, identity: Identity) -> Result<OwnedFd, SandboxError> {
    let fd = openat2(
        CWD,
        path,
        OFlags::PATH | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )
    .map_err(|_| blocked("cannot pin OCI bind source"))?;
    let info = fstat(&fd).map_err(|_| blocked("cannot inspect OCI bind source"))?;
    if (Identity {
        dev: info.st_dev,
        ino: info.st_ino,
    }) != identity
        || !matches!(
            FileType::from_raw_mode(info.st_mode),
            FileType::Directory | FileType::RegularFile | FileType::Socket
        )
    {
        return Err(blocked("OCI bind source changed after admission"));
    }
    Ok(fd)
}

fn verify_tool_source(path: &Path, identity: Identity) -> Result<OwnedFd, SandboxError> {
    if fs::canonicalize(path).ok().as_deref() != Some(path) {
        return Err(blocked(
            "tool bind source must be canonical and contain no symlinks",
        ));
    }
    let pin = pin_mount(path, identity)?;
    let info = fstat(&pin).map_err(|_| blocked("cannot inspect tool bind source"))?;
    if FileType::from_raw_mode(info.st_mode) != FileType::Directory
        || info.st_uid != current_euid()
        || info.st_mode & 0o7777 != 0o711
    {
        return Err(blocked(
            "tool bind source must be an owner-controlled traverse-only directory",
        ));
    }
    let parent = path
        .parent()
        .ok_or_else(|| blocked("tool bind source has no parent"))?;
    let parent_fd = openat2(
        CWD,
        parent,
        OFlags::PATH | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS,
    )
    .map_err(|_| blocked("cannot pin tool bind parent"))?;
    let parent_info = fstat(&parent_fd).map_err(|_| blocked("cannot inspect tool bind parent"))?;
    if FileType::from_raw_mode(parent_info.st_mode) != FileType::Directory
        || parent_info.st_uid != current_euid()
        || parent_info.st_mode & 0o7777 != 0o700
    {
        return Err(blocked(
            "tool bind parent must be an owner-controlled private directory",
        ));
    }
    Ok(pin)
}

fn check_free_space(store: &Path, minimum_mib: u32) -> Result<(), SandboxError> {
    let info = statvfs(store).map_err(|_| blocked("cannot verify OCI storage free space"))?;
    let available = u128::from(info.f_bavail) * u128::from(info.f_frsize);
    if available < u128::from(minimum_mib) * 1024 * 1024 {
        return Err(blocked("OCI storage has insufficient available space"));
    }
    Ok(())
}

fn temporary_name(state: &Path) -> Result<String, SandboxError> {
    let error = || blocked("cannot allocate a private OCI container name");
    let ticket = Container::create(state, "noko-oci-").map_err(|_| error())?;
    let name = ticket
        .path()
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(error)?
        .to_owned();
    ticket.destroy().map_err(|_| error())?;
    Ok(name)
}

fn environment_fd(bytes: &[u8]) -> Result<OwnedFd, SandboxError> {
    let error = || blocked("cannot seal OCI environment");
    let fd = memfd_create(
        "noko-oci-environment",
        MemfdFlags::CLOEXEC | MemfdFlags::ALLOW_SEALING,
    )
    .map_err(|_| error())?;
    let mut file = File::from(fd);
    file.write_all(bytes).map_err(|_| error())?;
    file.rewind().map_err(|_| error())?;
    fcntl_add_seals(
        &file,
        SealFlags::WRITE | SealFlags::GROW | SealFlags::SHRINK | SealFlags::SEAL,
    )
    .map_err(|_| error())?;
    Ok(file.into())
}

fn private_directories(
    policy: &ValidatedPolicy,
    state_source: &Path,
) -> Result<[Root; 2], SandboxError> {
    // The proc descriptor path names the already pinned state, even if its
    // original pathname changes during preparation.
    let root = Root::open(state_source, false, None)
        .map_err(|_| blocked("cannot pin OCI state directory"))?;
    if Some(root.identity()) != policy.mount_identity(policy.state_dir()) {
        return Err(blocked("OCI state directory changed after admission"));
    }
    let info = root
        .stat_at("")
        .map_err(|_| blocked("cannot inspect OCI state directory"))?
        .info;
    let uid = current_euid();
    if info.kind != FileKind::Directory || info.uid != uid || info.mode & 0o022 != 0 {
        return Err(blocked("OCI state directory must be owner-controlled"));
    }
    let check = OwnerCheck {
        want_dir: true,
        require_single_link: false,
        allowed_perm: Some(0o700),
    };
    let prepare = |leaf, path| {
        let expected = policy.mount_identity(path);
        if expected.is_none() {
            match root.mkdir_at(leaf, 0o700) {
                Ok(()) | Err(FsafeError::AlreadyExists) => {}
                Err(_) => return Err(blocked("cannot prepare private OCI runtime directories")),
            }
        }
        let directory = root
            .open_dir(leaf)
            .map_err(|_| blocked("cannot pin private OCI runtime directory"))?;
        if expected.is_some_and(|identity| directory.identity() != identity) {
            return Err(blocked("OCI runtime directory changed after admission"));
        }
        let info = directory
            .stat_at("")
            .map_err(|_| blocked("cannot inspect private OCI runtime directory"))?
            .info;
        noko_fsafe::check_owner_policy(&info, &check, uid)
            .map_err(|_| blocked("OCI runtime directories must be private"))?;
        Ok(directory)
    };
    Ok([
        prepare("home", policy.home_dir())?,
        prepare("tmp", policy.temp_dir())?,
    ])
}

fn require_same_mount_authority(
    admitted: &ValidatedPolicy,
    renewed: &ValidatedPolicy,
    private: &[Root; 2],
) -> Result<(), SandboxError> {
    let unchanged_paths = admitted.working_dir() == renewed.working_dir()
        && admitted.state_dir() == renewed.state_dir()
        && admitted.home_dir() == renewed.home_dir()
        && admitted.temp_dir() == renewed.temp_dir()
        && admitted.read_paths() == renewed.read_paths()
        && admitted.write_paths() == renewed.write_paths()
        && admitted.credential_paths() == renewed.credential_paths()
        && admitted.reserved_owner_paths() == renewed.reserved_owner_paths()
        && admitted.plugin_socket() == renewed.plugin_socket();
    let unchanged_identities = admitted
        .read_paths()
        .iter()
        .chain(admitted.write_paths())
        .chain(admitted.credential_paths())
        .map(PathBuf::as_path)
        .chain(admitted.plugin_socket())
        .all(|path| {
            let expected = if path == admitted.home_dir() {
                Some(private[0].identity())
            } else if path == admitted.temp_dir() {
                Some(private[1].identity())
            } else {
                admitted.mount_identity(path)
            };
            renewed.mount_identity(path) == expected
        });
    if !unchanged_paths || !unchanged_identities {
        return Err(blocked("OCI mount authority changed during preparation"));
    }
    Ok(())
}

pub(super) async fn inspect_tool(
    profile: &super::tool::ToolContainerProfile,
    host: &HostPaths,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    until: SystemTime,
) -> Result<String, OciRunError> {
    if cancel.is_cancelled() {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    let binary = trusted_executable(profile.resolved.runner_path())?;
    let (_, image_id) = prepare_engine(
        &profile.resolved,
        &binary,
        host,
        profile.limits,
        Some(until),
        runner,
        &cancel,
        profile.docker_host(),
    )
    .await?;
    let normalized = image_id.strip_prefix("sha256:").unwrap_or(&image_id);
    if profile.image.as_str().strip_prefix("sha256:") != Some(normalized) {
        return Err(blocked("local OCI image ID does not match the admitted digest").into());
    }
    Ok(format!("sha256:{normalized}"))
}

pub(super) async fn run_tool(
    profile: &super::tool::ToolContainerProfile,
    host: &HostPaths,
    mut invocation: super::tool::ToolInvocation,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, OciRunError> {
    if cancel.is_cancelled() {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    let runtime = profile.resolved.runtime();
    let mut rootless_docker = false;
    if runtime == ContainerRuntime::Docker {
        let binary = trusted_executable(profile.resolved.runner_path())?;
        let mut info = client(&binary, runtime, host, profile.docker_host());
        info.args.extend([
            "info".into(),
            "--format".into(),
            "{{json .SecurityOptions}}".into(),
        ]);
        info.deadline = Some(invocation.deadline.into());
        let security = probe(info, runner, &cancel).await?;
        rootless_docker = super::rootless_detection::security_is_rootless(&security.stdout)
            .ok_or_else(|| blocked("Docker security options are malformed"))?;
        if rootless_docker {
            let mut context = client(&binary, runtime, host, profile.docker_host());
            context.args.extend(["context".into(), "inspect".into()]);
            context.deadline = Some(invocation.deadline.into());
            let selected = probe(context, runner, &cancel).await?;
            if !super::rootless_detection::detected(
                &security.stdout,
                &selected.stdout,
                current_euid(),
            ) {
                return Err(
                    blocked("rootless Docker context endpoint could not be verified").into(),
                );
            }
        }
    }
    let until = deadline(profile.limits.timeout).map_or(invocation.deadline, |d: SystemTime| {
        d.min(invocation.deadline)
    });
    let binary = trusted_executable(profile.resolved.runner_path())?;
    let (binary, image_id) = prepare_engine(
        &profile.resolved,
        &binary,
        host,
        profile.limits,
        Some(until),
        runner,
        &cancel,
        profile.docker_host(),
    )
    .await?;
    let normalized = image_id.strip_prefix("sha256:").unwrap_or(&image_id);
    if profile.image.as_str().strip_prefix("sha256:") != Some(normalized) {
        return Err(blocked("local OCI image ID does not match the admitted digest").into());
    }
    let mut pins = Vec::new();
    let mut mounts = Vec::new();
    let mut sources = Vec::new();
    for ((path, identity), destination) in &invocation.read_only_files {
        let pin = verify_tool_source(path, *identity)?;
        let source = path
            .to_str()
            .ok_or_else(|| blocked("invalid tool bind source"))?;
        mounts.push((destination.clone(), source.to_owned()));
        sources.push((path.clone(), *identity));
        pins.push(pin);
    }
    if rootless_docker {
        rootless::prove(
            profile,
            host,
            &invocation,
            &binary,
            &image_id,
            runner,
            &cancel,
        )
        .await?;
    }
    let id = temporary_name(&host.state_dir)?;
    let env_fd = environment_fd(&[])?;
    invocation.deadline = until;
    let mut spec = command::tool_command(
        invocation,
        runtime,
        &binary,
        profile.limits,
        &id,
        &image_id,
        mounts,
    )?;
    profile.add_cgroup_manager(&mut spec.args)?;
    spec.extra_files.push(env_fd);
    add_docker_host(&mut spec, runtime, profile.docker_host());
    if runtime == ContainerRuntime::Podman {
        add_podman_home(&mut spec, host);
    }
    settle(
        id,
        runtime,
        &binary,
        host,
        spec,
        pins,
        runner,
        cancel,
        profile.docker_host(),
        &sources,
    )
    .await
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::DirBuilderExt;

    use super::*;
    use crate::{NetworkPolicy, SandboxBackend, SandboxIpcProfile};

    #[test]
    fn tool_bind_source_requires_traverse_only_stage_and_private_parent() {
        use std::os::unix::fs::PermissionsExt;
        let parent = tempfile::tempdir().unwrap();
        let parent_path = parent.path().canonicalize().unwrap();
        fs::set_permissions(&parent_path, fs::Permissions::from_mode(0o700)).unwrap();
        let stage = parent_path.join("stage");
        fs::create_dir(&stage).unwrap();
        fs::set_permissions(&stage, fs::Permissions::from_mode(0o711)).unwrap();
        let metadata = fs::metadata(&stage).unwrap();
        let identity = Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        };
        assert!(verify_tool_source(&stage, identity).is_ok());
        fs::set_permissions(&stage, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(verify_tool_source(&stage, identity).is_err());
        fs::set_permissions(&stage, fs::Permissions::from_mode(0o711)).unwrap();
        fs::set_permissions(&parent_path, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(verify_tool_source(&stage, identity).is_err());
        fs::set_permissions(&parent_path, fs::Permissions::from_mode(0o700)).unwrap();
    }

    #[test]
    fn docker_endpoint_is_forwarded_only_to_docker_clients() {
        let host = HostPaths {
            app_root: "/tmp".into(),
            owner_home: "/tmp".into(),
            state_dir: "/tmp".into(),
        };
        for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
            let spec = client(
                Path::new("/usr/bin/engine"),
                runtime,
                &host,
                Some("unix:///run/user/1/docker.sock"),
            );
            let endpoint = spec.env.iter().find(|(key, _)| key == "DOCKER_HOST");
            if runtime == ContainerRuntime::Docker {
                assert_eq!(
                    endpoint.map(|(_, value)| value.as_str()),
                    Some("unix:///run/user/1/docker.sock")
                );
            } else {
                assert!(endpoint.is_none());
            }
        }
    }

    #[test]
    fn private_directories_extend_only_the_admitted_state() {
        let fixture = tempfile::tempdir().unwrap();
        let base = fixture.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: base.join("app"),
            owner_home: base.join("owner"),
            state_dir: base.join("state"),
        };
        let policy = SandboxPolicy {
            backend: SandboxBackend::Container,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: base.join("work"),
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        };
        for directory in [
            &host.app_root,
            &host.owner_home,
            &host.state_dir,
            &policy.working_dir,
        ] {
            fs::DirBuilder::new().mode(0o700).create(directory).unwrap();
        }
        let admitted = validate_sandbox_policy(&policy, &host).unwrap();
        assert!(admitted.mount_identity(admitted.home_dir()).is_none());
        assert!(admitted.mount_identity(admitted.temp_dir()).is_none());
        assert!(private_directories(&admitted, &host.owner_home).is_err());
        assert!(!host.owner_home.join("home").exists());
        assert!(!host.owner_home.join("tmp").exists());

        let state = pin_mount(
            admitted.state_dir(),
            admitted.mount_identity(admitted.state_dir()).unwrap(),
        )
        .unwrap();
        let state_source = fd_source(&state);
        let private = private_directories(&admitted, Path::new(&state_source)).unwrap();
        let renewed = validate_sandbox_policy(&policy, &host).unwrap();
        require_same_mount_authority(&admitted, &renewed, &private).unwrap();
        assert!(require_same_mount_authority(&admitted, &admitted, &private).is_err());
    }
}
