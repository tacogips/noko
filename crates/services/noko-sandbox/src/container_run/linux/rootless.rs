use std::path::{Path, PathBuf};

use super::{
    blocked, client, command, environment_fd, probe, remove, temporary_name, verify_tool_source,
};
use crate::ContainerRuntime;

/// Exercise the image with the same mounts and sandbox flags as the real invocation.
pub(super) async fn prove(
    profile: &super::super::tool::ToolContainerProfile,
    host: &crate::HostPaths,
    invocation: &super::super::tool::ToolInvocation,
    binary: &Path,
    image_id: &str,
    runner: &dyn noko_procrun::ProcessRunner,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(), super::OciRunError> {
    let ((path, _), destination) = invocation
        .read_only_files
        .first()
        .ok_or_else(|| blocked("rootless Docker probe has no stage directory"))?;
    let mut pins = Vec::new();
    for ((source, identity), _) in &invocation.read_only_files {
        pins.push(verify_tool_source(source, *identity)?);
    }
    let entry = std::fs::read_dir(path)
        .map_err(|_| blocked("rootless Docker probe cannot inspect stage directory"))?
        .find_map(|entry| {
            let entry = entry.ok()?;
            entry
                .file_type()
                .ok()?
                .is_file()
                .then(|| entry.file_name().into_string().ok())
                .flatten()
        })
        .ok_or_else(|| blocked("rootless Docker probe has no stage file"))?;
    let guest_file = destination
        .join(entry)
        .to_str()
        .ok_or_else(|| blocked("rootless Docker probe file path is invalid"))?
        .to_owned();
    let args = match invocation.program.file_name().and_then(|n| n.to_str()) {
        Some("ffprobe") => vec![
            "-v".into(),
            "error".into(),
            "-show_format".into(),
            guest_file,
        ],
        Some("ffmpeg") => vec![
            "-v".into(),
            "error".into(),
            "-i".into(),
            guest_file,
            "-f".into(),
            "null".into(),
            "-".into(),
        ],
        _ => return Err(blocked("rootless Docker probe requires a supported media tool").into()),
    };
    let mounts: Vec<(PathBuf, String)> = invocation
        .read_only_files
        .iter()
        .map(|((source, _), dest)| (dest.clone(), source.to_string_lossy().into_owned()))
        .collect();
    let probe_invocation = super::super::tool::ToolInvocation {
        program: invocation.program.clone(),
        args,
        read_only_files: Vec::new(),
        // Docker create prints a container ID regardless of the media output limit.
        stdout_limit: 16 * 1024,
        stderr_limit: 16 * 1024,
        deadline: invocation.deadline,
    };
    let name = temporary_name(&host.state_dir)?;
    let mut spec = command::tool_command(
        probe_invocation,
        ContainerRuntime::Docker,
        binary,
        profile.limits,
        &name,
        image_id,
        mounts,
    )?;
    let verb = spec
        .args
        .iter_mut()
        .find(|arg| *arg == "run")
        .ok_or_else(|| blocked("rootless Docker probe command is invalid"))?;
    *verb = "create".into();
    spec.extra_files.push(environment_fd(&[])?);
    super::add_docker_host(&mut spec, ContainerRuntime::Docker, profile.docker_host());
    let pins = noko_procrun::ProcessResources::named(pins, name.clone());
    runner.retain_resources(pins.clone());
    let result = async {
        probe(spec, runner, cancel).await?;
        let mut inspect = client(
            binary,
            ContainerRuntime::Docker,
            host,
            profile.docker_host(),
        );
        inspect.deadline = Some(invocation.deadline.into());
        inspect
            .args
            .extend(["container".into(), "inspect".into(), name.clone()]);
        let output = probe(inspect, runner, cancel).await?;
        if !inspect_matches(&output.stdout, invocation) {
            return Err(blocked("rootless Docker probe isolation inspection failed").into());
        }
        for ((source, identity), _) in &invocation.read_only_files {
            verify_tool_source(source, *identity)?;
        }
        let mut start = client(
            binary,
            ContainerRuntime::Docker,
            host,
            profile.docker_host(),
        );
        start.deadline = Some(invocation.deadline.into());
        start
            .args
            .extend(["start".into(), "--attach".into(), name.clone()]);
        probe(start, runner, cancel).await?;
        for ((source, identity), _) in &invocation.read_only_files {
            verify_tool_source(source, *identity)?;
        }
        Ok(())
    }
    .await;
    let cleanup = remove(
        &name,
        ContainerRuntime::Docker,
        binary,
        host,
        runner,
        profile.docker_host(),
    )
    .await;
    if cleanup.is_ok() {
        runner.release_resources(&pins);
    }
    super::super::cleanup_outcome(cleanup, name, pins)?;
    result
}

fn inspect_matches(output: &[u8], invocation: &super::super::tool::ToolInvocation) -> bool {
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(output) else {
        return false;
    };
    let Some(items) = value.as_array().filter(|items| items.len() == 1) else {
        return false;
    };
    let item = &items[0];
    if item.pointer("/Config/User").and_then(|v| v.as_str()) != Some("65534:65534")
        || item
            .pointer("/HostConfig/NetworkMode")
            .and_then(|v| v.as_str())
            != Some("none")
    {
        return false;
    }
    let Some(mounts) = item.get("Mounts").and_then(|v| v.as_array()) else {
        return false;
    };
    mounts.len() == invocation.read_only_files.len()
        && invocation
            .read_only_files
            .iter()
            .all(|((source, _), dest)| {
                mounts.iter().any(|mount| {
                    mount.get("Type").and_then(|v| v.as_str()) == Some("bind")
                        && mount.get("Source").and_then(|v| v.as_str()) == source.to_str()
                        && mount.get("Destination").and_then(|v| v.as_str()) == dest.to_str()
                        && mount.get("RW").and_then(|v| v.as_bool()) == Some(false)
                })
            })
}
