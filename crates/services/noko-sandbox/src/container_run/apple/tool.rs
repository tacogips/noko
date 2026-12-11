//! Constrained media tool execution through Apple Container custody.
use super::super::{
    OciRunError, UnverifiedContainer, blocked,
    tool::{ToolContainerProfile, ToolInvocation},
};
use super::{custody::RecoveryEntry, launch};
use crate::HostPaths;
use noko_procrun::{ProcessRunner, ProcrunError, RunResult};
use std::{os::unix::fs::MetadataExt, time::SystemTime};
use tokio_util::sync::CancellationToken;

pub(crate) async fn inspect(
    profile: &ToolContainerProfile,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    deadline: SystemTime,
) -> Result<String, OciRunError> {
    let (_, digest) = inspect_image(profile, runner, cancel, deadline).await?;
    Ok(digest)
}

async fn inspect_image(
    profile: &ToolContainerProfile,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    deadline: SystemTime,
) -> Result<(String, String), OciRunError> {
    let admission = profile
        .apple_admission
        .as_ref()
        .ok_or_else(|| blocked("Apple Container admission is missing"))?;
    if profile
        .resolved
        .runner_path()
        .canonicalize()
        .ok()
        .as_deref()
        != Some(admission.cli_path())
        || admission.cli.sha256() != admission.custody.cli_sha256
    {
        return Err(blocked("Apple Container CLI changed since admission").into());
    }
    resolve_image(profile, runner, cancel, deadline).await
}

async fn resolve_image(
    profile: &ToolContainerProfile,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    deadline: SystemTime,
) -> Result<(String, String), OciRunError> {
    let admission = profile
        .apple_admission
        .as_ref()
        .ok_or_else(|| blocked("Apple Container admission is missing"))?;
    let list = launch::invoke(
        admission,
        runner,
        vec![
            "image".into(),
            "list".into(),
            "--format".into(),
            "json".into(),
        ],
        cancel.clone(),
        deadline,
        16 * 1024 * 1024,
    )
    .await?;
    if list.exit_code != 0 || list.signaled || list.truncated {
        return Err(blocked("Apple Container image inventory unavailable").into());
    }
    let images: serde_json::Value = serde_json::from_slice(&list.stdout)
        .map_err(|_| blocked("Apple Container image inventory invalid"))?;
    let reference = images
        .as_array()
        .and_then(|images| {
            images.iter().find(|v| {
                v.pointer("/configuration/descriptor/digest")
                    .and_then(|v| v.as_str())
                    == Some(profile.image.as_str())
            })
        })
        .and_then(|v| v.pointer("/configuration/name"))
        .and_then(|v| v.as_str())
        .filter(|name| {
            !name.is_empty()
                && !name.starts_with('-')
                && name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"./:_-".contains(&b))
        })
        .ok_or_else(|| blocked("Apple Container image is unavailable"))?
        .to_owned();
    let result = launch::invoke(
        admission,
        runner,
        vec!["image".into(), "inspect".into(), reference.clone()],
        cancel,
        deadline,
        1024 * 1024,
    )
    .await?;
    if result.exit_code != 0 || result.signaled || result.truncated {
        return Err(blocked("Apple Container image is unavailable").into());
    }
    let digest = format!(
        "sha256:{}",
        launch::image_digest(&result.stdout)
            .ok_or_else(|| blocked("Apple Container image digest is invalid"))?
    );
    if digest != profile.image.as_str() {
        return Err(blocked("local OCI image ID does not match the admitted digest").into());
    }
    Ok((reference, digest))
}

pub(crate) async fn run(
    profile: &ToolContainerProfile,
    host: &HostPaths,
    invocation: ToolInvocation,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, OciRunError> {
    use rustix::fs::{CloneFlags, Mode, OFlags, fclonefileat, open};
    if cancel.is_cancelled() {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    let admission = profile
        .apple_admission
        .as_ref()
        .ok_or_else(|| blocked("Apple Container admission is missing"))?;
    let deadline = invocation
        .deadline
        .min(SystemTime::now() + profile.limits.timeout);
    let (reference, digest) = inspect_image(profile, runner, cancel.clone(), deadline).await?;
    let mut attempt = admission
        .custody
        .reserve()
        .map_err(|_| blocked("Apple Container custody is unavailable"))?;
    let staged = (|| -> Result<_, OciRunError> {
        attempt
            .stage
            .mkdir_at("ro", 0o700)
            .map_err(|_| blocked("Apple Container staging is unavailable"))?;
        let ro = attempt
            .stage
            .open_dir("ro")
            .map_err(|_| blocked("Apple Container staging is unavailable"))?;
        let mut mounts = Vec::new();
        let mut pins = Vec::new();
        let mut entries = Vec::new();
        for (i, ((path, identity), dest)) in invocation.read_only_files.iter().enumerate() {
            // A tool has no access to any plugin storage, including ancestors.
            for root in [
                host.app_root.join("plugins"),
                host.owner_home.join(".noko/plugins"),
            ] {
                if path.starts_with(&root) || root.starts_with(path) {
                    return Err(blocked("tool input overlaps plugin storage").into());
                }
            }
            let fd = open(
                path,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(|_| blocked("tool input unavailable"))?;
            let file = std::fs::File::from(fd);
            let metadata = file
                .metadata()
                .map_err(|_| blocked("tool input unavailable"))?;
            if path.canonicalize().ok().as_deref() != Some(path)
                || metadata.dev() != identity.dev
                || metadata.ino() != identity.ino
                || metadata.uid() != noko_fsafe::current_euid()
                || metadata.mode() & 0o7777 != 0o711
            {
                return Err(blocked("tool input changed or unsafe").into());
            }
            let leaf = i.to_string();
            fclonefileat(&file, &ro, &leaf, CloneFlags::empty())
                .map_err(|_| blocked("tool input cannot be cloned safely"))?;
            let tree = ro
                .open_dir(&leaf)
                .map_err(|_| blocked("tool input unavailable"))?;
            let inventory = tree
                .inventory_bounded(100_000)
                .map_err(|_| blocked("tool input cannot be inventoried"))?
                .ok_or_else(|| blocked("tool input too large"))?;
            let mut size = 0u64;
            for entry in &inventory {
                let components: Vec<_> = std::path::Path::new(&entry.path).components().collect();
                if components
                    .windows(2)
                    .any(|pair| pair[0].as_os_str() == ".noko" && pair[1].as_os_str() == "plugins")
                {
                    return Err(blocked("tool input contains plugin storage").into());
                }
                if !matches!(
                    entry.info.kind,
                    noko_fsafe::FileKind::Directory | noko_fsafe::FileKind::Regular
                ) {
                    return Err(blocked("tool input contains forbidden entry").into());
                }
                if entry.info.kind == noko_fsafe::FileKind::Regular
                    && entry.info.mode & 0o111 != 0
                    && std::path::Path::new(&entry.path)
                        .file_name()
                        .and_then(|v| v.to_str())
                        .is_some_and(|v| v.starts_with("noko-"))
                {
                    return Err(blocked("tool input contains a forbidden executable").into());
                }
                size = size.saturating_add(entry.info.size);
                if size > 1024 * 1024 * 1024 {
                    return Err(blocked("tool input too large").into());
                }
            }
            ro.seal_execution_readonly(&leaf)
                .map_err(|_| blocked("tool input cannot be sealed"))?;
            // The guest runs as nobody, so sealed clones must be traversable and
            // readable by that UID. The custody tree remains private on the host.
            use std::os::fd::AsFd;
            for entry in &inventory {
                let path = std::path::Path::new(&entry.path);
                let parent = path
                    .parent()
                    .and_then(|p| p.to_str())
                    .ok_or_else(|| blocked("invalid tool input"))?;
                let name = path
                    .file_name()
                    .ok_or_else(|| blocked("invalid tool input"))?;
                let dir = tree
                    .open_dir(parent)
                    .map_err(|_| blocked("tool input unavailable"))?;
                let fd = rustix::fs::openat(
                    dir.as_fd(),
                    name,
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
                .map_err(|_| blocked("tool input unavailable"))?;
                let mode = if entry.info.kind == noko_fsafe::FileKind::Directory {
                    0o555
                } else {
                    0o444
                };
                rustix::fs::fchmod(&fd, Mode::from_raw_mode(mode))
                    .map_err(|_| blocked("tool input cannot be made readable"))?;
            }
            rustix::fs::fchmod(tree.as_fd(), Mode::from_raw_mode(0o555))
                .map_err(|_| blocked("tool input cannot be made readable"))?;
            let source = ro
                .stable_path()
                .map_err(|_| blocked("tool input unavailable"))?
                .join(&leaf);
            if !super::stage::mount_option_valid(&source) || !super::stage::mount_option_valid(dest)
            {
                return Err(blocked("invalid tool mount").into());
            }
            entries.push(RecoveryEntry {
                kind: "clone".into(),
                guest: dest.to_string_lossy().into_owned(),
                source: source.to_string_lossy().into_owned(),
                dev: identity.dev,
                ino: identity.ino,
            });
            mounts.push((source, dest.clone()));
            pins.push(file.into());
        }
        attempt
            .set_state("staged", entries)
            .map_err(|_| blocked("Apple Container custody record could not be written"))?;
        Ok((mounts, pins))
    })();
    let (mounts, pins) = match staged {
        Ok(value) => value,
        Err(error) => {
            attempt.retire().map_err(|_| OciRunError::Cleanup)?;
            return Err(error);
        }
    };
    let name = format!("noko-{}", attempt.attempt);
    let id = admission.custody._root.identity();
    let mut args = vec![
        "create".into(),
        "--name".into(),
        name.clone(),
        "--label".into(),
        format!("noko.custody={:x}-{:x}", id.dev, id.ino),
        "--label".into(),
        format!("noko.attempt={}", attempt.attempt),
        "--read-only".into(),
        "--cap-drop".into(),
        "ALL".into(),
        "--user".into(),
        "65534:65534".into(),
        "--network".into(),
        "none".into(),
        "--no-dns".into(),
        "--cpus".into(),
        profile.limits.cpus.to_string(),
        "--memory".into(),
        format!("{}M", profile.limits.memory_mib),
        "--ulimit".into(),
        format!("nproc={}:{}", profile.limits.pids, profile.limits.pids),
        "--workdir".into(),
        "/".into(),
        "--entrypoint".into(),
        invocation.program.to_string_lossy().into_owned(),
    ];
    for (source, dest) in &mounts {
        args.extend([
            "--mount".into(),
            format!(
                "type=bind,source={},target={},readonly",
                source.display(),
                dest.display()
            ),
        ]);
    }
    args.extend(["--".into(), reference]);
    args.extend(invocation.args);
    if let Err(error) = admission.cli.rebind() {
        attempt.retire().map_err(|_| OciRunError::Cleanup)?;
        return Err(error.into());
    }
    if attempt.mark_launching().is_err() {
        attempt.retire().map_err(|_| OciRunError::Cleanup)?;
        return Err(blocked("Apple Container custody record could not be written").into());
    }
    let created = launch::invoke(admission, runner, args, cancel.clone(), deadline, 4096).await;
    let created_ok = created
        .as_ref()
        .is_ok_and(|r| r.exit_code == 0 && !r.signaled && !r.truncated);
    let inspected = if created_ok {
        launch::invoke(
            admission,
            runner,
            vec!["inspect".into(), name.clone()],
            cancel.clone(),
            deadline,
            1024 * 1024,
        )
        .await
        .ok()
    } else {
        None
    };
    let isolated = inspected.as_ref().is_some_and(|r| {
        r.exit_code == 0
            && !r.signaled
            && !r.truncated
            && serde_json::from_slice::<serde_json::Value>(&r.stdout)
                .ok()
                .and_then(|v| {
                    v.as_array()
                        .and_then(|a| (a.len() == 1).then(|| a[0].clone()))
                })
                .is_some_and(|v| {
                    v.get("id").and_then(|v| v.as_str()) == Some(name.as_str())
                        && v.pointer("/configuration/networks")
                            .and_then(|v| v.as_array())
                            .is_some_and(Vec::is_empty)
                        && v.pointer("/status/networks")
                            .and_then(|v| v.as_array())
                            .is_some_and(Vec::is_empty)
                        && v.pointer("/configuration/image/descriptor/digest")
                            .and_then(|v| v.as_str())
                            == Some(digest.as_str())
                        && v.pointer("/configuration/readOnly")
                            .and_then(|v| v.as_bool())
                            == Some(true)
                        && v.pointer("/configuration/initProcess/user/raw/userString")
                            .and_then(|v| v.as_str())
                            == Some("65534:65534")
                })
    });
    let result = if isolated && !cancel.is_cancelled() {
        match admission.cli.rebind() {
            Ok(()) => {
                let mut command =
                    admission
                        .cli
                        .command(vec!["start".into(), "--attach".into(), name.clone()]);
                command.deadline = Some(deadline.into());
                command.stdout_limit = Some(invocation.stdout_limit);
                command.stderr_limit = Some(invocation.stderr_limit);
                command.output_limit = Some(
                    invocation
                        .stdout_limit
                        .saturating_add(invocation.stderr_limit),
                );
                runner
                    .run(command, cancel.clone())
                    .await
                    .map_err(OciRunError::Process)
            }
            Err(error) => Err(error.into()),
        }
    } else {
        Err(blocked("Apple Container isolation guard failed").into())
    };
    if !launch::cleanup(
        admission,
        runner,
        &name,
        cancel.is_cancelled() || result.is_err(),
    )
    .await
    {
        return Err(OciRunError::Unverified(UnverifiedContainer {
            name,
            pins: attempt.into_unverified(pins),
        }));
    }
    attempt.retire().map_err(|_| OciRunError::Cleanup)?;
    if cancel.is_cancelled() {
        return Err(OciRunError::Process(ProcrunError::Cancelled));
    }
    let result = result?;
    if result.exit_code == 125 {
        return Err(blocked("Apple Container isolation guard failed").into());
    }

    Ok(result)
}
