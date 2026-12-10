//! Apple Container launch and lifecycle settlement.
use super::super::{ContainerLimits, OciRunError, UnverifiedContainer, blocked, command};
use super::{
    AppleContainerAdmission,
    custody::AttemptCustody,
    stage::{self, StagedMount},
};
use crate::{
    GuestSettings, HostPaths, NetworkPolicy, ResolvedContainer, SandboxError, SandboxIpcProfile,
    SandboxPolicy, validate_sandbox_policy,
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{
    io::Write,
    os::{fd::OwnedFd, unix::fs::MetadataExt},
    path::Path,
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

#[cfg(test)]
thread_local! {
    pub(super) static PRE_LAUNCH_TEST_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        std::cell::RefCell::new(None);
}

pub(super) fn image_digest(output: &[u8]) -> Option<String> {
    let json: serde_json::Value = serde_json::from_slice(output).ok()?;
    let entries = json.as_array()?;
    if entries.len() != 1 {
        return None;
    }
    let digest = entries[0]
        .get("configuration")?
        .get("descriptor")?
        .get("digest")?
        .as_str()?
        .strip_prefix("sha256:")?;
    if digest.len() != 64
        || !digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return None;
    }
    Some(digest.into())
}

pub(super) fn image_path(output: &[u8]) -> Option<String> {
    const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    let json: serde_json::Value = serde_json::from_slice(output).ok()?;
    let entries = json.as_array()?;
    let variants = entries.first()?.get("variants")?.as_array()?;
    if entries.len() != 1 {
        return None;
    }
    let architecture = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86_64" => "amd64",
        _ => return None,
    };
    let mut matches = variants.iter().filter(|variant| {
        variant.pointer("/platform/os").and_then(|v| v.as_str()) == Some("linux")
            && variant
                .pointer("/platform/architecture")
                .and_then(|v| v.as_str())
                == Some(architecture)
    });
    let variant = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    let Some(env) = variant.pointer("/config/config/Env") else {
        return Some(DEFAULT_PATH.into());
    };
    let mut path = None;
    for value in env.as_array()? {
        let value = value.as_str()?;
        if let Some(value) = value.strip_prefix("PATH=") {
            if path.is_some() || value.contains(['\r', '\n', '\0']) {
                return None;
            }
            path = Some(value.to_owned());
        }
    }
    Some(path.unwrap_or_else(|| DEFAULT_PATH.into()))
}

fn inspect_matches(output: &[u8], name: &str) -> bool {
    serde_json::from_slice::<serde_json::Value>(output)
        .ok()
        .and_then(|json| json.as_array().cloned())
        .is_some_and(|entries| {
            entries.len() == 1 && entries[0].get("id").and_then(|id| id.as_str()) == Some(name)
        })
}

pub(super) async fn invoke(
    admission: &AppleContainerAdmission,
    runner: &dyn ProcessRunner,
    args: Vec<String>,
    cancel: CancellationToken,
    deadline: SystemTime,
    output_limit: u64,
) -> Result<RunResult, OciRunError> {
    admission.cli.rebind()?;
    let mut command = admission.cli.command(args);
    command.deadline = Some(deadline.into());
    command.output_limit = Some(output_limit);
    runner
        .run(command, cancel)
        .await
        .map_err(OciRunError::Process)
}
fn environment_fd(attempt: &AttemptCustody, bytes: &[u8]) -> Result<OwnedFd, OciRunError> {
    use rustix::fs::{AtFlags, Mode, OFlags, openat, unlinkat};
    let fd = openat(
        &attempt.stage,
        ".environment",
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::from_raw_mode(0o600),
    )
    .map_err(|_| blocked("Apple Container environment is unavailable"))?;
    let mut file = std::fs::File::from(fd);
    file.write_all(bytes)
        .map_err(|_| blocked("Apple Container environment is unavailable"))?;
    file.sync_all()
        .map_err(|_| blocked("Apple Container environment is unavailable"))?;
    let read = openat(
        &attempt.stage,
        ".environment",
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(|_| blocked("Apple Container environment is unavailable"))?;
    unlinkat(&attempt.stage, ".environment", AtFlags::empty())
        .map_err(|_| blocked("Apple Container environment is unavailable"))?;
    Ok(read)
}
/// The image's working directory unless the node names none.
fn guest_workdir(guest: &GuestSettings, policy_dir: &Path) -> String {
    guest
        .working_dir
        .clone()
        .unwrap_or_else(|| policy_dir.to_string_lossy().into_owned())
}

/// The scratch `--tmpfs`, which may not touch a host mount.
fn scratch_flags<'a>(
    guest: &GuestSettings,
    mut targets: impl Iterator<Item = &'a Path>,
) -> Result<Vec<String>, SandboxError> {
    let Some(scratch) = &guest.scratch else {
        return Ok(Vec::new());
    };
    if targets.any(|target| target.starts_with(scratch) || Path::new(scratch).starts_with(target)) {
        return Err(blocked("container workspace overlaps a host mount"));
    }
    Ok(vec!["--tmpfs".into(), scratch.clone()])
}

fn unchanged(mounts: &[StagedMount]) -> bool {
    mounts
        .iter()
        .all(|mount| mount.shadow_targets.iter().all(|target| target.unchanged()))
        && mounts.iter().filter(|mount| !mount.readonly).all(|mount| {
            let Ok(fd) = rustix::fs::open(
                &mount.source,
                rustix::fs::OFlags::RDONLY
                    | rustix::fs::OFlags::DIRECTORY
                    | rustix::fs::OFlags::NOFOLLOW
                    | rustix::fs::OFlags::CLOEXEC,
                rustix::fs::Mode::empty(),
            ) else {
                return false;
            };
            let Ok(stat) = std::fs::File::from(fd).metadata() else {
                return false;
            };
            stat.dev() == mount.identity.dev && stat.ino() == mount.identity.ino
        })
}
pub(super) async fn cleanup(
    admission: &AppleContainerAdmission,
    runner: &dyn ProcessRunner,
    name: &str,
    stop: bool,
) -> bool {
    let cancel = CancellationToken::new();
    let deadline = SystemTime::now() + Duration::from_secs(10);
    if stop {
        let _ = invoke(
            admission,
            runner,
            vec!["stop".into(), "--time".into(), "5".into(), name.into()],
            cancel.clone(),
            deadline,
            4096,
        )
        .await;
    }
    let Ok(deleted) = invoke(
        admission,
        runner,
        vec!["delete".into(), "--force".into(), name.into()],
        cancel.clone(),
        deadline,
        4096,
    )
    .await
    else {
        return false;
    };
    if deleted.signaled || deleted.truncated {
        return false;
    }
    let Ok(list) = invoke(
        admission,
        runner,
        vec!["list".into(), "--all".into(), "--quiet".into()],
        cancel,
        deadline,
        1024 * 1024,
    )
    .await
    else {
        return false;
    };
    list.exit_code == 0
        && !list.signaled
        && !list.truncated
        && std::str::from_utf8(&list.stdout)
            .is_ok_and(|out| !out.lines().any(|line| line.trim() == name))
}
#[allow(clippy::too_many_arguments)]
pub(crate) async fn run(
    resolved: &ResolvedContainer,
    policy: &SandboxPolicy,
    host: &HostPaths,
    limits: ContainerLimits,
    mut spec: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    admission: &AppleContainerAdmission,
) -> Result<RunResult, OciRunError> {
    if cancel.is_cancelled() {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    if resolved.guest().bundle.is_some() {
        return Err(blocked("bundle files are delivered only through Docker or Podman").into());
    }
    let admitted = validate_sandbox_policy(policy, host)?;
    command::validate_guest_program(&spec, &admitted)?;
    // A verified CLI and a projection do not prove that virtiofs carries
    // AF_UNIX connections. Do not grant PluginIpc until that probe exists.
    if admitted.ipc() == SandboxIpcProfile::PluginIpc {
        return Err(blocked("plugin IPC unavailable in Apple Container").into());
    }
    if admission.cli.sha256() != admission.custody.cli_sha256
        || resolved.runner_path().canonicalize().ok().as_deref()
            != Some(admission.cli.cli_path.as_path())
    {
        return Err(blocked("Apple Container CLI changed since admission").into());
    }
    let deadline = spec
        .deadline
        .map(SystemTime::from)
        .map_or(SystemTime::now() + limits.timeout, |requested| {
            requested.min(SystemTime::now() + limits.timeout)
        });
    let status = invoke(
        admission,
        runner,
        vec!["list".into(), "--all".into(), "--quiet".into()],
        cancel.clone(),
        deadline,
        1024 * 1024,
    )
    .await?;
    if status.exit_code != 0 || status.signaled {
        return Err(blocked("Apple Container services are not running").into());
    }
    let image = invoke(
        admission,
        runner,
        vec!["image".into(), "inspect".into(), resolved.image().into()],
        cancel.clone(),
        deadline,
        1024 * 1024,
    )
    .await?;
    if image.exit_code != 0 || image.signaled || image.truncated {
        return Err(blocked("Apple Container image is unavailable").into());
    }
    let digest = image_digest(&image.stdout)
        .ok_or_else(|| blocked("Apple Container image digest is invalid"))?;
    let default_path = if admission.projection.is_some() {
        Some(
            image_path(&image.stdout)
                .ok_or_else(|| blocked("Apple Container image PATH is invalid"))?,
        )
    } else {
        None
    };
    stage::validate(&admitted, host)?;
    if admitted
        .environment()
        .keys()
        .any(|key| key.starts_with('#'))
    {
        return Err(blocked("invalid Apple Container environment").into());
    }
    let mut environment = command::guest_environment(&admitted)?;
    let guest = spec
        .path
        .to_str()
        .ok_or_else(|| blocked("invalid OCI executable path"))?
        .to_owned();

    let mut attempt = admission
        .custody
        .reserve()
        .map_err(|_| blocked("Apple Container custody is unavailable"))?;
    let (mounts, projection) =
        match stage::prepare(&admitted, host, &mut attempt, admission.projection.as_ref()) {
            Ok(mounts) => mounts,
            Err(error) => {
                attempt.retire().map_err(|_| OciRunError::Cleanup)?;
                return Err(error.into());
            }
        };
    if let Some(projection) = &projection {
        let path = projection
            .path
            .to_str()
            .ok_or_else(|| blocked("invalid Apple Container plugin projection target"))?;
        environment = environment
            .split_inclusive(|byte| *byte == b'\n')
            .filter(|line| !line.starts_with(b"PATH="))
            .flatten()
            .copied()
            .collect();
        let image_path = default_path.as_deref().unwrap_or_default();
        let suffix = if image_path.is_empty() {
            String::new()
        } else {
            format!(":{image_path}")
        };
        environment.extend_from_slice(format!("PATH={path}{suffix}\n").as_bytes());
    }
    if attempt.validate_quarantine_devices(&mounts).is_err() {
        attempt.retire().map_err(|_| OciRunError::Cleanup)?;
        return Err(blocked(
            "Apple Container protected mount and quarantine must be on the same device",
        )
        .into());
    }
    let envfd = match environment_fd(&attempt, &environment) {
        Ok(fd) => fd,
        Err(error) => {
            attempt.retire().map_err(|_| OciRunError::Cleanup)?;
            return Err(error);
        }
    };
    let name = format!("noko-{}", attempt.attempt);
    let id = admission.custody._root.identity();
    let mut args = vec![
        "run".into(),
        "--name".into(),
        name.clone(),
        "--label".into(),
        format!("noko.custody={:x}-{:x}", id.dev, id.ino),
        "--label".into(),
        format!("noko.attempt={}", attempt.attempt),
        "--read-only".into(),
        "--cap-drop".into(),
        "ALL".into(),
        "--cpus".into(),
        limits.cpus.to_string(),
        "--memory".into(),
        format!("{}M", limits.memory_mib),
        "--ulimit".into(),
        format!("nproc={}:{}", limits.pids, limits.pids),
        "--progress".into(),
        "none".into(),
        "--env-file".into(),
        "/dev/fd/3".into(),
        "--workdir".into(),
        guest_workdir(resolved.guest(), admitted.working_dir()),
        "--entrypoint".into(),
        guest,
    ];
    if spec.stdin.is_some() {
        args.push("--interactive".into());
    }
    match admitted.network() {
        NetworkPolicy::Denied => {
            args.extend(["--network".into(), "none".into(), "--no-dns".into()])
        }
        NetworkPolicy::EgressAllowed => args.extend(["--network".into(), "default".into()]),
    }
    match scratch_flags(
        resolved.guest(),
        mounts.iter().map(|mount| mount.target.as_path()),
    ) {
        Ok(flags) => args.extend(flags),
        Err(error) => {
            attempt.retire().map_err(|_| OciRunError::Cleanup)?;
            return Err(error.into());
        }
    }
    for mount in &mounts {
        args.extend([
            "--mount".into(),
            format!(
                "type=bind,source={},target={}{}",
                mount.source.display(),
                mount.target.display(),
                if mount.readonly { ",readonly" } else { "" }
            ),
        ]);
    }
    args.extend(["--".into(), format!("{}@sha256:{digest}", resolved.image())]);
    args.append(&mut spec.args);
    if let Err(error) = admission.cli.rebind() {
        attempt.retire().map_err(|_| OciRunError::Cleanup)?;
        return Err(error.into());
    }
    #[cfg(test)]
    PRE_LAUNCH_TEST_HOOK.with(|hook| {
        if let Some(hook) = hook.borrow_mut().take() {
            hook();
        }
    });
    if !unchanged(&mounts) || projection.as_ref().is_some_and(|p| p.revalidate().is_err()) {
        attempt.retire().map_err(|_| OciRunError::Cleanup)?;
        return Err(blocked("Apple Container mount changed before launch").into());
    }
    if attempt.mark_launching().is_err() {
        attempt.retire().map_err(|_| OciRunError::Cleanup)?;
        return Err(blocked("Apple Container custody record could not be written").into());
    }
    spec.path = admission.cli.cli_path.clone();
    spec.args = args;
    spec.dir = None;
    spec.env = admission.cli.command(Vec::new()).env;
    spec.unset_env.clear();
    spec.inherit_env = false;
    spec.deadline = Some(deadline.into());
    spec.output_limit = Some(
        spec.output_limit
            .unwrap_or(128 * 1024 * 1024)
            .min(128 * 1024 * 1024),
    );
    spec.extra_files.push(envfd);
    let child_cancel = cancel.child_token();
    let future = runner.run(spec, child_cancel.clone());
    tokio::pin!(future);
    let mut interval = tokio::time::interval(Duration::from_millis(20));
    let mut drift = false;
    let mut cancelled = false;
    let result = loop {
        tokio::select! { result = &mut future => break result, _ = interval.tick() => if !unchanged(&mounts) || projection.as_ref().is_some_and(|p| p.revalidate().is_err()) { drift = true; child_cancel.cancel(); }, _ = cancel.cancelled(), if !cancelled => { cancelled = true; child_cancel.cancel(); } }
    };
    drift |= !unchanged(&mounts) || projection.as_ref().is_some_and(|p| p.revalidate().is_err());
    cancelled |= cancel.is_cancelled();
    let cleanup_cancel = CancellationToken::new();
    let inspect = invoke(
        admission,
        runner,
        vec!["inspect".into(), name.clone()],
        cleanup_cancel,
        SystemTime::now() + Duration::from_secs(10),
        1024 * 1024,
    )
    .await;
    let found = inspect.as_ref().is_ok_and(|result| {
        result.exit_code == 0
            && !result.signaled
            && !result.truncated
            && inspect_matches(&result.stdout, &name)
    });
    let stop = cancelled
        || drift
        || matches!(result, Err(ProcrunError::Cancelled | ProcrunError::Timeout));
    if !cleanup(admission, runner, &name, stop).await {
        let pins = mounts.into_iter().map(|mount| mount.pin).collect();
        let pins = attempt.into_unverified(pins);
        return Err(OciRunError::Unverified(UnverifiedContainer { name, pins }));
    }
    drift |= !unchanged(&mounts) || projection.as_ref().is_some_and(|p| p.revalidate().is_err());
    if drift {
        attempt
            .quarantine(&mounts)
            .map_err(|_| OciRunError::Cleanup)?;
    }
    attempt.retire().map_err(|_| OciRunError::Cleanup)?;
    if drift {
        return Err(blocked("Apple Container execution could not be verified").into());
    }
    if cancelled {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    let result = result.map_err(OciRunError::Process)?;
    if !found {
        return Err(blocked("Apple Container execution could not be verified").into());
    }
    if result.exit_code == 125 {
        return Err(blocked("Apple Container isolation guard failed").into());
    }
    Ok(result)
}

#[cfg(test)]
mod guest_tests {
    use super::*;

    fn guest(working_dir: Option<&str>, scratch: Option<&str>) -> GuestSettings {
        GuestSettings {
            working_dir: working_dir.map(str::to_owned),
            scratch: scratch.map(str::to_owned),
            bundle: None,
        }
    }

    #[test]
    fn guest_settings_select_the_workdir_and_scratch_space() {
        let policy = Path::new("/state/work");
        let plain = guest(None, None);
        assert_eq!(guest_workdir(&plain, policy), "/state/work");
        assert!(
            scratch_flags(&plain, std::iter::empty())
                .unwrap()
                .is_empty()
        );
        let node = guest(Some("/app"), Some("/workspace"));
        // The working directory stays the image's own; only scratch is a tmpfs.
        assert_eq!(guest_workdir(&node, policy), "/app");
        let mounts = ["/state", "/workspace-other"].map(Path::new);
        assert_eq!(
            scratch_flags(&node, mounts.into_iter()).unwrap(),
            ["--tmpfs", "/workspace"]
        );
    }

    #[test]
    fn scratch_space_never_overlaps_a_host_mount() {
        for mount in ["/workspace", "/workspace/inner", "/"] {
            let node = guest(None, Some("/workspace"));
            let error = scratch_flags(&node, std::iter::once(Path::new(mount)))
                .unwrap_err()
                .to_string();
            assert!(error.contains("overlaps a host mount"), "{mount}: {error}");
        }
    }
}
