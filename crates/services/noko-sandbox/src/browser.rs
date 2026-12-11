//! Narrow, network-denied interactive browser process preparation.
mod stage;
pub use stage::{BrowserStage, BrowserStageCreateError, BrowserStageParent};

use crate::{
    HostPaths, NetworkPolicy, PluginRootAccess, SandboxBackend, SandboxError, SandboxIpcProfile,
    SandboxPolicy, ValidatedPolicy,
};
use noko_fsafe::{FileInfo, FileKind, Root, current_euid};
use noko_procrun::{CommandSpec, InteractiveChild, ProcessRunner, SystemProcessRunner};
use std::{
    collections::{BTreeSet, HashMap},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

/// Explicit authority for the browser interpreter and its read-only dependencies.
pub struct BrowserLaunch<'a> {
    pub executable: &'a Path,
    pub script: &'a Path,
    pub stage: &'a BrowserStage,
    pub host: &'a HostPaths,
    pub dependency_roots: &'a [PathBuf],
    /// Canonical trusted Chromium cache, mounted read-only.
    pub chromium_cache: &'a Path,
}

/// Whether a failed launch can safely release its staging directory.
#[derive(Debug)]
pub enum BrowserLaunchError {
    /// The launch failed without an outstanding unverified process.
    Unavailable,
    /// A process may still be exiting; preserve its stage.
    ShutdownUnverified,
}
impl From<SandboxError> for BrowserLaunchError {
    fn from(_: SandboxError) -> Self {
        Self::Unavailable
    }
}

/// Probe confinement without secrets, revalidate bindings, and start the browser bridge.
/// The caller owns the private stage until the trusted protocol and natural process
/// exit confirm normal browser shutdown. Group termination alone cannot prove it.
pub async fn spawn_browser_bridge(
    input: BrowserLaunch<'_>,
    cancel: CancellationToken,
) -> Result<InteractiveChild, BrowserLaunchError> {
    spawn_browser(input, cancel, crate::BROWSER_BRIDGE_SCRIPT.as_bytes()).await
}

async fn spawn_browser(
    input: BrowserLaunch<'_>,
    cancel: CancellationToken,
    expected_script: &[u8],
) -> Result<InteractiveChild, BrowserLaunchError> {
    let blocked = || BrowserLaunchError::Unavailable;
    input.stage.require_identity().map_err(|_| blocked())?;
    let directory = input.stage.directory();
    if cancel.is_cancelled()
        || input.host.state_dir != directory
        || input.script.parent() != Some(directory)
    {
        return Err(blocked());
    }
    let stage = path_info(directory)?;
    if stage.identity != input.stage.root().identity()
        || stage.kind != FileKind::Directory
        || stage.uid != current_euid()
        || stage.mode & 0o777 != 0o700
    {
        return Err(blocked());
    }
    let executable = path_info(input.executable)?;
    if executable.kind != FileKind::Regular
        || executable.mode & 0o111 == 0
        || executable.mode & 0o6000 != 0
    {
        return Err(blocked());
    }
    let script = path_info(input.script)?;
    let root = input.stage.root();
    let leaf = input
        .script
        .file_name()
        .and_then(|v| v.to_str())
        .ok_or_else(blocked)?;
    let bytes = root
        .read_file_at_identity(leaf, expected_script.len() as u64, script.identity)
        .map_err(|_| blocked())?;
    if bytes != expected_script
        || script.kind != FileKind::Regular
        || script.uid != current_euid()
        || script.mode & 0o777 != 0o400
    {
        return Err(blocked());
    }
    let cache = std::fs::canonicalize(input.chromium_cache).map_err(|_| blocked())?;
    if cache != input.chromium_cache || path_info(&cache)?.kind != FileKind::Directory {
        return Err(blocked());
    }
    let mut reads = input.dependency_roots.to_vec();
    reads.push(input.executable.to_owned());
    reads.push(cache.clone());
    let policy = SandboxPolicy {
        backend: SandboxBackend::Auto,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: directory.to_owned(),
        read_paths: reads,
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: HashMap::from([(
            "PLAYWRIGHT_BROWSERS_PATH".into(),
            cache.to_str().ok_or_else(blocked)?.into(),
        )]),
    };
    #[cfg(target_os = "linux")]
    let mut policy = policy;
    #[cfg(target_os = "linux")]
    let covered = {
        // Admit the complete request first so omitted redundant mounts cannot
        // bypass reserved owner-path checks.
        let admitted = crate::policy::validate_with_working_access(
            &policy,
            input.host,
            PluginRootAccess::Writable,
        )?;
        let mut covered = Vec::new();
        for path in input.dependency_roots {
            if path.starts_with("/usr/lib") && path != Path::new("/usr/lib") {
                let root = covered_system_dependency(path)?;
                if admitted.mount_identity(path) != Some(root.identity()) {
                    return Err(blocked());
                }
                covered.push((path.clone(), root));
            }
        }
        policy
            .read_paths
            .retain(|path| !covered.iter().any(|(covered, _)| covered == path));
        covered
    };
    let mut probe = CommandSpec::new("/usr/bin/true");
    probe.inherit_env = false;
    probe.output_limit = Some(4096);
    probe.deadline = SystemTime::now()
        .checked_add(Duration::from_secs(2))
        .map(Into::into);
    let (mut probe, probed) = prepare(&policy, input.host, probe)?;
    let backend = probe.path.clone();
    let backend_info = path_info(&backend)?;
    probe.env.clear();
    let runner = SystemProcessRunner;
    #[cfg(target_os = "linux")]
    crate::bubblewrap::verify_backend(&probe, &runner, &cancel)
        .await
        .map_err(|_| BrowserLaunchError::ShutdownUnverified)?;
    let result = runner
        .run(probe, cancel.clone())
        .await
        .map_err(|_| BrowserLaunchError::ShutdownUnverified)?;
    if result.exit_code != 0 || result.signaled || result.truncated || cancel.is_cancelled() {
        return Err(blocked());
    }
    let mut command = CommandSpec::new(input.executable);
    command.inherit_env = false;
    command.args = vec![
        "-I".into(),
        "-u".into(),
        input.script.to_str().ok_or_else(blocked)?.into(),
    ];
    let (command, admitted) = prepare(&policy, input.host, command)?;
    if command.path != backend
        || !same(path_info(&backend)?, backend_info)
        || !same(path_info(input.executable)?, executable)
        || !same(path_info(input.script)?, script)
        || paths(&probed) != paths(&admitted)
    {
        return Err(blocked());
    }
    for path in paths(&admitted) {
        let id = admitted.mount_identity(path).ok_or_else(blocked)?;
        if probed.mount_identity(path) != Some(id) || path_info(path)?.identity != id {
            return Err(blocked());
        }
    }
    #[cfg(target_os = "linux")]
    for (path, root) in &covered {
        if root.require_identity().is_err() || path_info(path)?.identity != root.identity() {
            return Err(blocked());
        }
    }
    if cancel.is_cancelled() || input.stage.require_identity().is_err() {
        return Err(blocked());
    }
    runner
        .spawn_interactive(command)
        .map_err(|_| BrowserLaunchError::ShutdownUnverified)
}
#[cfg(target_os = "linux")]
fn covered_system_dependency(path: &Path) -> Result<Root, SandboxError> {
    use std::os::unix::fs::MetadataExt;
    let blocked = || SandboxError::PolicyBlocked("untrusted browser system dependency");
    if !path.starts_with("/usr/lib")
        || path == Path::new("/usr/lib")
        || std::fs::canonicalize(path).ok().as_deref() != Some(path)
    {
        return Err(blocked());
    }
    for ancestor in path.ancestors() {
        let info = std::fs::symlink_metadata(ancestor).map_err(|_| blocked())?;
        if !info.is_dir() || info.uid() != 0 || info.mode() & 0o022 != 0 {
            return Err(blocked());
        }
    }
    Root::open(path, true, None).map_err(|_| blocked())
}

fn paths(policy: &ValidatedPolicy) -> BTreeSet<&Path> {
    policy
        .read_paths()
        .iter()
        .chain(policy.write_paths())
        .map(PathBuf::as_path)
        .collect()
}
fn same(a: FileInfo, b: FileInfo) -> bool {
    a.identity == b.identity
        && a.kind == b.kind
        && a.uid == b.uid
        && a.mode == b.mode
        && a.nlink == b.nlink
}
fn path_info(path: &Path) -> Result<FileInfo, SandboxError> {
    let blocked = || SandboxError::PolicyBlocked("browser sandbox path unavailable");
    if !path.is_absolute() {
        return Err(blocked());
    }
    let root = Root::open(path.parent().ok_or_else(blocked)?, true, None).map_err(|_| blocked())?;
    let leaf = path
        .file_name()
        .and_then(|v| v.to_str())
        .ok_or_else(blocked)?;
    root.stat_at(leaf).map(|v| v.info).map_err(|_| blocked())
}
fn prepare(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    #[cfg(target_os = "macos")]
    {
        let (mut prepared, admitted) =
            crate::seatbelt::prepare_invocation(policy, host, command, PluginRootAccess::Writable)?;
        if prepared.args.first().map(String::as_str) != Some("-p") {
            return Err(SandboxError::PolicyBlocked(
                "invalid browser sandbox profile",
            ));
        }
        let profile = prepared.args.get_mut(1).ok_or(SandboxError::PolicyBlocked(
            "invalid browser sandbox profile",
        ))?;
        profile.push_str("(allow file-read* (literal \"/dev/urandom\"))\n(allow file-read* (literal \"/dev/random\"))\n");
        Ok((prepared, admitted))
    }
    #[cfg(target_os = "linux")]
    {
        crate::bubblewrap::prepare_browser(policy, host, command, PluginRootAccess::Writable)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (policy, host, command);
        Err(SandboxError::PolicyBlocked("browser isolation unavailable"))
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt};

    #[tokio::test]
    async fn real_confined_interactive_bridge_denies_network() {
        let temp = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(temp.path()).unwrap();
        let app = root.join("app");
        let owner = root.join("owner");
        let cache = root.join("cache");
        for path in [&app, &owner, &cache] {
            fs::create_dir(path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let stage = BrowserStage::create(&root).unwrap();
        let script = stage.script();
        let fixture = b"import socket,sys,json\nconfig=json.loads(sys.stdin.readline())\ns=socket.socket()\ntry:\n s.connect(('127.0.0.1', 9))\n print(json.dumps({'result':'connected'}),flush=True)\nexcept PermissionError:\n print(json.dumps({'url':config['url'],'method':'GET','resource_type':'document'}),flush=True)\n reply=json.loads(sys.stdin.readline())\n print(json.dumps({'result':reply['body']}),flush=True)\n";
        stage.write_fixture(fixture).unwrap();
        let host = HostPaths {
            app_root: app,
            owner_home: owner,
            state_dir: stage.directory().to_owned(),
        };
        let output = std::process::Command::new("/usr/bin/python3").args(["-c", "import os,sys;print(os.path.realpath(sys.executable));print(os.path.realpath(sys.prefix))"]).output().unwrap();
        assert!(output.status.success());
        let paths = String::from_utf8(output.stdout).unwrap();
        let mut lines = paths.lines();
        let executable = PathBuf::from(lines.next().unwrap());
        let dependencies = [PathBuf::from(lines.next().unwrap())];
        let mut child = spawn_browser(
            BrowserLaunch {
                executable: &executable,
                script: &script,
                stage: &stage,
                host: &host,
                dependency_roots: &dependencies,
                chromium_cache: &cache,
            },
            CancellationToken::new(),
            fixture,
        )
        .await
        .unwrap();
        child
            .write_stdin(b"{\"url\":\"https://example.test/\"}\n")
            .await
            .unwrap();
        let line = tokio::time::timeout(Duration::from_secs(10), child.read_stdout_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let route: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(route["url"], "https://example.test/");
        assert_eq!(route["method"], "GET");
        child
            .write_stdin(b"{\"body\":\"mediated\"}\n")
            .await
            .unwrap();
        let line = tokio::time::timeout(Duration::from_secs(10), child.read_stdout_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let terminal: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(terminal["result"], "mediated");
        let status = tokio::time::timeout(Duration::from_secs(2), child.wait_for_exit())
            .await
            .unwrap()
            .unwrap();
        assert!(status.success());
    }
}

#[cfg(all(test, target_os = "linux"))]
mod linux_tests {
    use super::*;

    #[test]
    fn covered_system_dependency_is_canonical_and_descriptor_pinned() {
        let candidate = std::fs::read_dir("/usr/lib")
            .unwrap()
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .find(|path| covered_system_dependency(path).is_ok())
            .expect("a trusted system library directory");
        let root = covered_system_dependency(&candidate).unwrap();
        assert_eq!(root.identity(), path_info(&candidate).unwrap().identity);
        assert!(covered_system_dependency(Path::new("/usr/lib")).is_err());
        assert!(covered_system_dependency(Path::new("/tmp")).is_err());
        let temp = tempfile::tempdir().unwrap();
        let link = temp.path().join("link");
        std::os::unix::fs::symlink(&candidate, &link).unwrap();
        assert!(covered_system_dependency(&link).is_err());
        let dot = candidate.join("..").join(candidate.file_name().unwrap());
        assert!(covered_system_dependency(&dot).is_err());
    }
}
