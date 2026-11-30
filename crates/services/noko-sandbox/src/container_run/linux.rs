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

    let mut info = client(&runtime_binary, runtime, host);
    info.deadline = spec.deadline;
    let (info_format, image_format) = match runtime {
        ContainerRuntime::Docker => (HOST_DOCKER, IMAGE_DOCKER),
        ContainerRuntime::Podman => (HOST_PODMAN, IMAGE_PODMAN),
        ContainerRuntime::AppleContainer => return Err(blocked("unsupported OCI runtime").into()),
    };
    info.args
        .extend(["info".into(), "--format".into(), info_format.into()]);
    let host_status = probe(info, runner, &cancel).await?;
    let store = command::local_store(&host_status.stdout, runtime)
        .ok_or_else(|| blocked("local OCI engine cannot enforce the required resource limits"))?;
    check_free_space(&store, limits.minimum_free_mib)?;

    let mut inspect = client(&runtime_binary, runtime, host);
    inspect.deadline = spec.deadline;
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
    let pins = noko_procrun::ProcessResources::named(pins, id.clone());
    runner.retain_resources(pins.clone());
    let run = runner.run(command, cancel).await;
    let outcome = match run {
        Ok(result) if !result.signaled && result.exit_code != 125 && !result.truncated => {
            runner.release_resources(&pins);
            return Ok(result);
        }
        Ok(result) if !result.signaled && result.exit_code != 125 => Ok(result),
        Ok(_) => Err(blocked("OCI runtime could not establish container isolation").into()),
        Err(error) => Err(process_error(error)),
    };
    // The host process may fail before the runtime removes its container.
    // Retain every source descriptor until that daemon-side cleanup has ended.
    let removed = remove(&id, runtime, &runtime_binary, host, runner).await;
    if removed.is_ok() {
        runner.release_resources(&pins);
    }
    super::cleanup_outcome(removed, id, pins)?;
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

fn client(path: &Path, runtime: ContainerRuntime, host: &HostPaths) -> CommandSpec {
    let mut command = CommandSpec::new(path);
    command.args = command::prefix(runtime);
    command.inherit_env = false;
    command.output_limit = Some(16 * 1024);
    if runtime == ContainerRuntime::Podman {
        add_podman_home(&mut command, host);
    }
    command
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
) -> Result<(), OciRunError> {
    let mut command = client(path, runtime, host);
    command.deadline = deadline(Duration::from_secs(5));
    command.args.extend([
        "rm".into(),
        "--force".into(),
        "--volumes".into(),
        "--".into(),
        id.to_owned(),
    ]);
    let removal = runner.run(command, CancellationToken::new()).await;
    if removal.is_ok_and(|output| !output.signaled && output.exit_code == 0) {
        return Ok(());
    }
    let mut query = client(path, runtime, host);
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

#[cfg(test)]
mod tests {
    use std::os::unix::fs::DirBuilderExt;

    use super::*;
    use crate::{NetworkPolicy, SandboxBackend, SandboxIpcProfile};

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
