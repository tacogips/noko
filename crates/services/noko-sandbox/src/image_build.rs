//! Local, content-addressed container image builds.
//!
//! The tag is a digest of the runtime, the Containerfile selection and every
//! file of the build context, so an unchanged context reuses its image. Nothing
//! is pushed, and Docker and Podman build without network access.
use std::{
    fs,
    path::{Component, Path, PathBuf},
    time::{Duration, SystemTime},
};

use noko_procrun::{CommandSpec, ProcessRunner};
use sha2::{Digest, Sha256};
use tokio_util::sync::CancellationToken;

use crate::ContainerRuntime;

const MAX_FILES: usize = 4096;
const MAX_BYTES: u64 = 64 * 1024 * 1024;
const BUILD_TIMEOUT: Duration = Duration::from_secs(900);
const PROBE_TIMEOUT: Duration = Duration::from_secs(30);

/// One build selected by trusted host composition. `context` and
/// `containerfile` name paths under `root`.
pub struct ImageBuild<'a> {
    pub runtime: ContainerRuntime,
    pub runner_path: &'a Path,
    pub root: &'a Path,
    pub context: &'a str,
    /// The engine container nodes will run on; the default engine when absent.
    pub endpoint: Option<&'a str>,
    pub containerfile: Option<&'a str>,
    /// Environment of the runtime client only; none of it reaches the image.
    pub client_environment: Vec<(String, String)>,
}

/// The image a build resolved to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BuiltImage {
    pub tag: String,
    pub cached: bool,
}

#[derive(Debug, thiserror::Error)]
pub enum ImageBuildError {
    #[error("build paths must name entries inside the workflow directory: {0}")]
    Path(String),
    #[error("build context may contain only regular files and directories: {0}")]
    Entry(String),
    #[error("build context exceeds {MAX_FILES} files or {MAX_BYTES} bytes")]
    TooLarge,
    #[error(
        "container runtime is unavailable: {0}; install and start it, or set \
         container.runnerPath or defaults.containerRuntime.runnerPath"
    )]
    Runtime(String),
    #[error("image build failed: {0}")]
    Failed(String),
}

/// A path under `root`, refusing `..`, symbolic links and anything outside.
/// Workflow loading may already have made an authored path absolute.
fn inside(root: &Path, authored: &str) -> Result<PathBuf, ImageBuildError> {
    let error = || ImageBuildError::Path(authored.to_owned());
    let mut path = Path::new(authored);
    if path.is_absolute() {
        path = path.strip_prefix(root).map_err(|_| error())?;
    }
    if authored.is_empty()
        || !path
            .components()
            .all(|part| matches!(part, Component::Normal(_) | Component::CurDir))
    {
        return Err(error());
    }
    let mut result = root.to_owned();
    for part in path.components() {
        if let Component::Normal(part) = part {
            result.push(part);
            if fs::symlink_metadata(&result)
                .map_err(|_| error())?
                .is_symlink()
            {
                return Err(error());
            }
        }
    }
    Ok(result)
}

fn collect(
    directory: &Path,
    files: &mut Vec<PathBuf>,
    entries: &mut usize,
) -> Result<(), ImageBuildError> {
    let failed = || ImageBuildError::Entry(directory.display().to_string());
    for entry in fs::read_dir(directory).map_err(|_| failed())? {
        let path = entry.map_err(|_| failed())?.path();
        *entries += 1;
        if *entries > MAX_FILES {
            return Err(ImageBuildError::TooLarge);
        }
        let metadata = fs::symlink_metadata(&path).map_err(|_| failed())?;
        if metadata.is_dir() {
            collect(&path, files, entries)?;
        } else if metadata.is_file() {
            files.push(path);
        } else {
            return Err(ImageBuildError::Entry(path.display().to_string()));
        }
    }
    Ok(())
}

fn field(hash: &mut Sha256, bytes: &[u8]) {
    hash.update((bytes.len() as u64).to_be_bytes());
    hash.update(bytes);
}

fn content_tag(
    runtime: ContainerRuntime,
    context: &Path,
    containerfile: &Path,
) -> Result<String, ImageBuildError> {
    let mut files = Vec::new();
    collect(context, &mut files, &mut 0)?;
    files.sort();
    files.push(containerfile.to_owned());
    let mut hash = Sha256::new();
    field(
        &mut hash,
        format!("noko/image-build/v1/{runtime:?}").as_bytes(),
    );
    let mut total = 0;
    for file in &files {
        let name = file.strip_prefix(context).unwrap_or(file);
        let failed = || ImageBuildError::Entry(file.display().to_string());
        let metadata = fs::symlink_metadata(file).map_err(|_| failed())?;
        total += metadata.len();
        if total > MAX_BYTES {
            return Err(ImageBuildError::TooLarge);
        }
        field(&mut hash, name.as_os_str().as_encoded_bytes());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let executable = metadata.permissions().mode() & 0o111 != 0;
            field(&mut hash, &[u8::from(executable)]);
        }
        field(&mut hash, &fs::read(file).map_err(|_| failed())?);
    }
    let digest: String = hash
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    Ok(format!("noko-build:{digest}"))
}

fn command(build: &ImageBuild<'_>, arguments: Vec<String>, timeout: Duration) -> CommandSpec {
    let mut spec = CommandSpec::new(build.runner_path);
    // The engine that container nodes run on, whatever the client's configured
    // context says; otherwise the run would not find the built image.
    spec.args = crate::engine_arguments(build.runtime, build.endpoint);
    spec.args.extend(arguments);
    spec.inherit_env = false;
    spec.env.clone_from(&build.client_environment);
    spec.deadline = SystemTime::now().checked_add(timeout).map(Into::into);
    spec.stdout_limit = Some(4 * 1024 * 1024);
    spec.stderr_limit = Some(4 * 1024 * 1024);
    spec.output_limit = Some(8 * 1024 * 1024);
    spec
}

/// Point a container node payload at the image its `build` produced. The one
/// substitution shared by provisioning and binding.
pub fn apply_built_image(payload: &mut serde_json::Value, tag: &str) {
    if let Some(container) = payload
        .get_mut("container")
        .and_then(serde_json::Value::as_object_mut)
        && container.remove("build").is_some()
    {
        container.insert("image".into(), tag.into());
    }
}

/// Reuse the image for this exact content, or build it with the local runtime.
pub async fn build_image(
    build: ImageBuild<'_>,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<BuiltImage, ImageBuildError> {
    let context = inside(build.root, build.context)?;
    let containerfile = match build.containerfile {
        Some(path) => inside(build.root, path)?,
        None => inside(
            build.root,
            &format!("{}/Containerfile", build.context.trim_end_matches('/')),
        )?,
    };
    if !context.is_dir() || !containerfile.is_file() {
        return Err(ImageBuildError::Path(build.context.to_owned()));
    }
    // The engine is not part of the tag: the cache probe asks that engine.
    let tag = content_tag(build.runtime, &context, &containerfile)?;
    let inspect = vec!["image".into(), "inspect".into(), tag.clone()];
    let probe = runner
        .run(command(&build, inspect, PROBE_TIMEOUT), cancel.clone())
        .await
        .map_err(|_| ImageBuildError::Runtime(build.runner_path.display().to_string()))?;
    if probe.exit_code == 0 && !probe.signaled {
        return Ok(BuiltImage { tag, cached: true });
    }
    let text = |path: &Path| {
        path.to_str()
            .map(str::to_owned)
            .ok_or_else(|| ImageBuildError::Path(path.display().to_string()))
    };
    let mut arguments = vec![
        "build".into(),
        "-t".into(),
        tag.clone(),
        "-f".into(),
        text(&containerfile)?,
    ];
    if build.runtime != ContainerRuntime::AppleContainer {
        arguments.extend(["--network".into(), "none".into()]);
    }
    arguments.push(text(&context)?);
    let result = runner
        .run(command(&build, arguments, BUILD_TIMEOUT), cancel)
        .await
        .map_err(|error| ImageBuildError::Failed(error.to_string()))?;
    if result.exit_code != 0 || result.signaled {
        let stderr = String::from_utf8_lossy(&result.stderr);
        let tail: String = stderr
            .chars()
            .skip(stderr.chars().count().saturating_sub(600))
            .collect();
        return Err(ImageBuildError::Failed(tail));
    }
    Ok(BuiltImage { tag, cached: false })
}

#[cfg(test)]
mod tests;
