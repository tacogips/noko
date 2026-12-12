use std::path::{Path, PathBuf};

use noko_fsafe::{Container, FileKind, Identity, Root, current_euid};
use noko_sandbox::{HostPaths, NetworkPolicy};

use super::{Entry, PluginLaunchError, PluginLaunchHost, PluginLaunchOptions, PluginStoragePaths};

const MAX_ENV_VALUE_BYTES: usize = 256 * 1024;
const BUILD_PREFIX: &str = ".noko-plugin-build-";

pub(super) struct ChildEnvironment {
    pub host: HostPaths,
    pub variables: Vec<(String, String)>,
    pub read_paths: Vec<PathBuf>,
    pub write_paths: Vec<PathBuf>,
}

pub(super) struct BuildRuntime(Option<Container>);

impl BuildRuntime {
    pub(super) fn finish(mut self) -> Result<(), PluginLaunchError> {
        if let Some(runtime) = self.0.take() {
            runtime
                .destroy()
                .map_err(|_| PluginLaunchError::CleanupFailed)?;
        }
        Ok(())
    }
}

impl Drop for BuildRuntime {
    fn drop(&mut self) {
        if let Some(runtime) = self.0.take() {
            let _ = runtime.destroy();
        }
    }
}

pub(super) fn prepare_build_runtime(
    host: &PluginLaunchHost,
) -> Result<(BuildRuntime, PluginStoragePaths), PluginLaunchError> {
    let parent = host
        .build_runtime_parent
        .as_deref()
        .ok_or(PluginLaunchError::InvalidInput)?;
    let root = Root::open(parent, true, None).map_err(|_| PluginLaunchError::InvalidInput)?;
    let info = root
        .stat_at("")
        .map_err(|_| PluginLaunchError::InvalidInput)?
        .info;
    if info.uid != current_euid() || info.mode & 0o7777 != 0o700 {
        return Err(PluginLaunchError::InvalidInput);
    }
    let container = Container::create(parent, BUILD_PREFIX)
        .map_err(|_| PluginLaunchError::sandbox_blocked("build runtime creation failed"))?;
    let directory = container.path().to_owned();
    let runtime = BuildRuntime(Some(container));
    let actor = root
        .open_dir(
            directory
                .file_name()
                .and_then(|name| name.to_str())
                .ok_or(PluginLaunchError::InvalidInput)?,
        )
        .map_err(|_| PluginLaunchError::sandbox_blocked("build runtime directory unavailable"))?;
    if runtime.0.as_ref().map(|c| c.root().identity()) != Some(actor.identity()) {
        return Err(PluginLaunchError::sandbox_blocked(
            "build runtime identity changed",
        ));
    }
    actor.mkdir_at("config", 0o700).map_err(|_| {
        PluginLaunchError::sandbox_blocked("build config directory creation failed")
    })?;
    actor
        .mkdir_at("state", 0o700)
        .map_err(|_| PluginLaunchError::sandbox_blocked("build state directory creation failed"))?;
    let paths = PluginStoragePaths {
        installed: directory.join("unused"),
        config: directory.join("config"),
        state: directory.join("state"),
        logs: directory.join("logs"),
    };
    Ok((runtime, paths))
}

pub(super) fn build_environment(
    host: &PluginLaunchHost,
    entry: &Entry,
    options: &PluginLaunchOptions<'_>,
) -> Result<ChildEnvironment, PluginLaunchError> {
    approved_program(&host.worker_executable)?;
    let mut variables = Vec::new();
    for (name, path) in [
        ("NOKO_BIN_PATH", &host.worker_executable),
        ("NOKO_PLUGIN_ROOT", &entry.root),
        ("NOKO_PLUGIN_CONFIG_DIR", &entry.storage.config),
        ("NOKO_PLUGIN_STATE_DIR", &entry.storage.state),
    ] {
        variables.push((name.to_owned(), absolute_utf8(path)?.to_owned()));
    }
    variables.push((
        "NOKO_PLUGIN_ID".to_owned(),
        entry.registration.plugin_id().as_str().to_owned(),
    ));

    let mut read_paths = vec![host.worker_executable.clone(), entry.executable.clone()];
    let mut write_paths = vec![entry.storage.config.clone(), entry.storage.state.clone()];
    let workflow = &options.workflow_paths;
    if let Some(working) = &workflow.working_dir {
        variables.push((
            "NOKO_WORKFLOW_WORKING_DIR".into(),
            absolute_utf8(working)?.to_owned(),
        ));
        read_paths.push(working.clone());
    }
    if let Some(artifact) = &workflow.artifact_dir {
        variables.push((
            "NOKO_ARTIFACT_DIR".into(),
            absolute_utf8(artifact)?.to_owned(),
        ));
        write_paths.push(artifact.clone());
    }
    if !workflow.allowed_read_roots.is_empty() {
        let paths = workflow
            .allowed_read_roots
            .iter()
            .map(|path| absolute_utf8(path))
            .collect::<Result<Vec<_>, _>>()?;
        let encoded = serde_json::to_string(&paths).map_err(|_| PluginLaunchError::InvalidInput)?;
        bounded(&encoded)?;
        variables.push(("NOKO_PLUGIN_ALLOWED_READ_ROOTS".into(), encoded));
        read_paths.extend(workflow.allowed_read_roots.iter().cloned());
    }
    if let Some(event) = &entry.event {
        variables.push(("NOKO_PLUGIN_EVENT_JSON".into(), event.clone()));
    }
    if options.network == NetworkPolicy::EgressAllowed
        && let Some(url) = &host.api_url
    {
        if !matches!(url.scheme(), "http" | "https")
            || !url.has_host()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err(PluginLaunchError::InvalidInput);
        }
        bounded(url.as_str())?;
        variables.push(("NOKO_API_URL".into(), url.as_str().to_owned()));
    }
    Ok(ChildEnvironment {
        host: HostPaths {
            app_root: host.app_root.clone(),
            owner_home: host.owner_home.clone(),
            state_dir: entry.storage.state.clone(),
        },
        variables,
        read_paths,
        write_paths,
    })
}

pub(super) fn command_environment(
    entry: &Entry,
) -> Result<Vec<(String, String)>, PluginLaunchError> {
    let mut variables = Vec::new();
    for (name, path) in [
        ("NOKO_PLUGIN_ROOT", &entry.root),
        ("NOKO_PLUGIN_CONFIG_DIR", &entry.storage.config),
        ("NOKO_PLUGIN_STATE_DIR", &entry.storage.state),
    ] {
        variables.push((name.to_owned(), absolute_utf8(path)?.to_owned()));
    }
    variables.push((
        "NOKO_PLUGIN_ID".to_owned(),
        entry.registration.plugin_id().as_str().to_owned(),
    ));
    Ok(variables)
}

pub(super) fn event_payload(value: &serde_json::Value) -> Result<String, PluginLaunchError> {
    let mut value = value.clone();
    value.sort_all_objects();
    let payload = serde_json::to_string(&value).map_err(|_| PluginLaunchError::InvalidInput)?;
    bounded(&payload)?;
    Ok(payload)
}

pub(super) fn approved_program(path: &Path) -> Result<Identity, PluginLaunchError> {
    absolute_utf8(path)?;
    let parent = path.parent().ok_or(PluginLaunchError::InvalidInput)?;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(PluginLaunchError::InvalidInput)?;
    let root = Root::open(parent, true, None).map_err(|_| PluginLaunchError::EntryUnavailable)?;
    let info = root
        .stat_at(name)
        .map_err(|_| PluginLaunchError::EntryUnavailable)?
        .info;
    if info.kind != FileKind::Regular
        || (info.uid != 0 && info.uid != current_euid())
        || info.nlink != 1
        || info.mode & 0o6022 != 0
        || info.mode & 0o111 == 0
    {
        return Err(PluginLaunchError::EntryUnavailable);
    }
    Ok(info.identity)
}

fn absolute_utf8(path: &Path) -> Result<&str, PluginLaunchError> {
    let value = path.to_str().ok_or(PluginLaunchError::InvalidInput)?;
    if !path.is_absolute()
        || value.chars().any(char::is_control)
        || noko_fsafe::clean_lexical(value) != value
    {
        return Err(PluginLaunchError::InvalidInput);
    }
    bounded(value)?;
    Ok(value)
}

fn bounded(value: &str) -> Result<(), PluginLaunchError> {
    if value.len() > MAX_ENV_VALUE_BYTES {
        return Err(PluginLaunchError::InvalidInput);
    }
    Ok(())
}

/// Ensure explicitly granted values cannot override trusted host variables.
pub(super) fn grants_disjoint(
    variables: &[(String, String)],
    grants: &[(String, zeroize::Zeroizing<String>)],
) -> bool {
    grants
        .iter()
        .all(|(name, _)| variables.iter().all(|(host_name, _)| host_name != name))
}

#[cfg(test)]
mod tests {
    use super::event_payload;

    #[test]
    fn event_payload_uses_feature_off_json_bytes() {
        let value = serde_json::from_str(r#"{"z":{"y":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            event_payload(&value).unwrap(),
            r#"{"a":0,"z":{"a":2,"y":1}}"#
        );
    }
}
