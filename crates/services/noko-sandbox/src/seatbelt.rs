//! macOS Seatbelt profile rendering and bounded argv-only launch.

mod build_hook;

pub(crate) use build_hook::PinnedBuildHook;

use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
};

use noko_fsafe::{FileInfo, FileKind, FsafeError, OwnerCheck, Root, current_euid};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use tokio_util::sync::CancellationToken;

use crate::{
    HostPaths, NetworkPolicy, PluginRootAccess, SandboxBackend, SandboxError, SandboxIpcProfile,
    SandboxPolicy, ValidatedPolicy, policy::validate_with_working_access,
};

const BACKEND: &str = "/usr/bin/sandbox-exec";
const SYSTEM_READS: &[&str] = &[
    "/System/Library",
    "/usr/lib",
    "/usr/share",
    "/usr/bin",
    "/bin",
    "/sbin",
    "/private/var/db/timezone",
];
const SYSTEM_FILES: &[&str] = &[
    "/dev/null",
    "/private/etc/hosts",
    "/private/etc/protocols",
    "/private/etc/services",
    "/private/etc/ssl/cert.pem",
    // Public library configuration that system curl reads before any request.
    "/private/etc/ssl/openssl.cnf",
    "/private/var/run/resolv.conf",
];
const OWNER_DIRECTORY: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};

/// A Seatbelt policy or subprocess failure.
#[derive(Debug, thiserror::Error)]
pub enum SeatbeltError {
    #[error(transparent)]
    Policy(#[from] SandboxError),
    #[error("confined subprocess failed")]
    Process(#[source] ProcrunError),
}

fn denied(reason: &'static str) -> SandboxError {
    SandboxError::PolicyBlocked(reason)
}

/// Render the narrow Seatbelt policy. The launch path freshly validates the
/// underlying host bindings before using this profile.
pub fn render_seatbelt_profile(policy: &ValidatedPolicy) -> Result<String, SandboxError> {
    render_profile(policy, None)
}

fn render_profile(
    policy: &ValidatedPolicy,
    staged_executable: Option<&Path>,
) -> Result<String, SandboxError> {
    if !matches!(
        policy.backend(),
        SandboxBackend::Auto | SandboxBackend::Seatbelt
    ) {
        return Err(denied("policy does not select Seatbelt"));
    }
    let system = SYSTEM_READS.iter().map(Path::new);
    let reads = policy
        .read_paths()
        .iter()
        .map(PathBuf::as_path)
        .chain(policy.credential_paths().iter().map(PathBuf::as_path))
        .chain(system)
        .collect::<BTreeSet<_>>();
    let writes = policy.write_paths();
    let ancestors = reads
        .iter()
        .copied()
        .chain(writes.iter().map(PathBuf::as_path))
        .flat_map(|path| path.ancestors().skip(1))
        .collect::<BTreeSet<_>>();

    let mut profile = String::from(concat!(
        "(version 1)\n",
        "(deny default)\n",
        "(allow process-fork)\n",
        "(allow process-exec)\n",
        "(allow signal (target same-sandbox))\n",
        "(allow sysctl-read)\n",
        "(allow file-read-metadata)\n",
    ));
    for parent in ancestors {
        rule(&mut profile, "allow file-read-data", "literal", parent)?;
    }
    for path in reads {
        rule(&mut profile, "allow file-read*", "subpath", path)?;
    }
    for path in writes {
        rule(&mut profile, "allow file-read*", "subpath", path)?;
        rule(&mut profile, "allow file-write*", "subpath", path)?;
        // Writable content is never executable. The last matching rule wins,
        // so this must follow the general process-exec allow.
        rule(&mut profile, "deny process-exec", "subpath", path)?;
    }
    for path in SYSTEM_FILES {
        rule(&mut profile, "allow file-read*", "literal", Path::new(path))?;
    }
    rule(
        &mut profile,
        "allow file-write-data",
        "literal",
        Path::new("/dev/null"),
    )?;
    for credential in policy
        .credential_paths()
        .iter()
        .chain(policy.deny_write_paths())
    {
        rule(&mut profile, "deny file-write*", "subpath", credential)?;
    }
    if policy.network() == NetworkPolicy::EgressAllowed {
        profile.push_str(concat!(
            "(allow network-outbound (remote ip))\n",
            "(allow mach-lookup (global-name \"com.apple.trustd.agent\"))\n",
            "(allow mach-lookup (global-name \"com.apple.SystemConfiguration.configd\"))\n",
        ));
        socket_rule(
            &mut profile,
            "allow",
            "literal",
            Path::new("/private/var/run/mDNSResponder"),
        )?;
    }
    if policy.ipc() == SandboxIpcProfile::PluginIpc {
        let socket = policy
            .plugin_socket()
            .ok_or_else(|| denied("plugin IPC socket is unavailable"))?;
        socket_rule(&mut profile, "allow", "literal", socket)?;
    }
    if let Some(executable) = staged_executable {
        build_hook::rules(&mut profile, executable, policy.working_dir())?;
    }
    // Retain explicit owner denies even if an allowlisted system path is an ancestor.
    for owner in policy.reserved_owner_paths() {
        rule(&mut profile, "deny file*", "subpath", owner)?;
        // An owner path may be a directory: deny every socket beneath it too.
        socket_rule(&mut profile, "deny", "subpath", owner)?;
    }
    Ok(profile)
}

fn rule(
    profile: &mut String,
    operation: &str,
    filter: &str,
    path: &Path,
) -> Result<(), SandboxError> {
    profile.push_str(&format!("({operation} ({filter} {}))\n", literal(path)?));
    Ok(())
}

fn socket_rule(
    profile: &mut String,
    access: &str,
    filter: &str,
    path: &Path,
) -> Result<(), SandboxError> {
    profile.push_str(&format!(
        "({access} network-outbound (local unix-socket ({filter} {})))\n",
        literal(path)?
    ));
    Ok(())
}

fn literal(path: &Path) -> Result<String, SandboxError> {
    let text = path
        .to_str()
        .ok_or_else(|| denied("Seatbelt path is not valid UTF-8"))?;
    if !path.is_absolute() || text.bytes().any(|byte| byte < 32 || byte == 127) {
        return Err(denied("invalid Seatbelt literal path"));
    }
    Ok(format!(
        "\"{}\"",
        text.replace('\\', "\\\\").replace('"', "\\\"")
    ))
}

/// Validate, prepare private runtime directories, and launch only through Seatbelt.
/// A missing backend, invalid mount, or failed sandbox setup never launches the
/// original command directly.
pub async fn run_seatbelt(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, SeatbeltError> {
    run_seatbelt_with_access(
        policy,
        host,
        command,
        runner,
        cancel,
        PluginRootAccess::Writable,
    )
    .await
}

/// Launch a general command with only explicitly granted writable paths.
pub async fn run_seatbelt_explicit_writes(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, SeatbeltError> {
    run_seatbelt_with_access(
        policy,
        host,
        command,
        runner,
        cancel,
        crate::PluginRootAccess::ExplicitWrites,
    )
    .await
}

/// Launch with a read-only working directory; explicitly granted writable paths remain bounded.
pub async fn run_seatbelt_read_only(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<RunResult, SeatbeltError> {
    run_seatbelt_with_access(
        policy,
        host,
        command,
        runner,
        cancel,
        PluginRootAccess::ReadOnly,
    )
    .await
}

async fn run_seatbelt_with_access(
    policy: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
    access: PluginRootAccess,
) -> Result<RunResult, SeatbeltError> {
    let (invocation, _) = prepare_invocation(policy, host, command, access)?;
    runner
        .run(invocation, cancel)
        .await
        .map_err(|error| match error {
            ProcrunError::Launch(_) => denied("could not launch the Seatbelt backend").into(),
            error => SeatbeltError::Process(error),
        })
}

pub(crate) fn prepare_invocation(
    requested: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    access: PluginRootAccess,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    prepare_with_build_hook(requested, host, command, access, None)
}

/// As [`prepare_invocation`], additionally letting one pinned build executable
/// run from the writable working directory. Only plugin build staging may pass
/// `build_hook`.
pub(crate) fn prepare_with_build_hook(
    requested: &SandboxPolicy,
    host: &HostPaths,
    mut command: CommandSpec,
    access: PluginRootAccess,
    build_hook: Option<PinnedBuildHook<'_>>,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    if !matches!(
        requested.backend,
        SandboxBackend::Auto | SandboxBackend::Seatbelt
    ) {
        return Err(denied("policy does not select Seatbelt"));
    }
    require_backend()?;
    #[cfg(unix)]
    if !command.extra_files.is_empty() {
        return Err(denied(
            "Seatbelt cannot accept caller-provided file descriptors",
        ));
    }
    let admitted = validate_with_working_access(requested, host, access)?;
    if command
        .dir
        .as_ref()
        .is_some_and(|path| path != &requested.working_dir && path != admitted.working_dir())
    {
        return Err(denied(
            "child working directory conflicts with sandbox policy",
        ));
    }
    require_program(&command.path, &admitted, build_hook)?;
    private_directories(&admitted, true)?;
    // Resolve again after setup; never use stale lexical input as a mount path.
    let admitted = validate_with_working_access(requested, host, access)?;
    private_directories(&admitted, false)?;
    for path in admitted
        .read_paths()
        .iter()
        .chain(admitted.write_paths())
        .chain(admitted.credential_paths())
    {
        let info = path_info(path)?;
        if !matches!(info.kind, FileKind::Directory | FileKind::Regular) {
            return Err(denied("Seatbelt mount is unavailable"));
        }
    }
    let staged = require_program(&command.path, &admitted, build_hook)?;
    let profile = render_profile(&admitted, staged.then_some(command.path.as_path()))?;
    let program = command
        .path
        .to_str()
        .ok_or_else(|| denied("child executable is not valid UTF-8"))?;
    let mut argv = vec!["-p".to_owned(), profile, program.to_owned()];
    argv.append(&mut command.args);
    command.path = PathBuf::from(BACKEND);
    command.args = argv;
    command.dir = Some(admitted.working_dir().to_owned());
    command.inherit_env = admitted.inherit_env();
    command.env = admitted
        .environment()
        .iter()
        .map(|(name, value)| (name.clone(), value.clone()))
        .collect();
    command.unset_env.clear();
    command
        .validate()
        .map_err(|_| denied("invalid confined command"))?;
    Ok((command, admitted))
}

fn require_backend() -> Result<(), SandboxError> {
    if !cfg!(target_os = "macos") {
        return Err(denied("Seatbelt requires macOS"));
    }
    let info =
        path_info(Path::new(BACKEND)).map_err(|_| denied("Seatbelt executable is unavailable"))?;
    if info.kind != FileKind::Regular
        || info.uid != 0
        || info.mode & 0o111 == 0
        || info.mode & 0o022 != 0
    {
        return Err(denied("Seatbelt executable is not a trusted system binary"));
    }
    Ok(())
}

/// Returns whether `path` runs under the pinned staging exception.
fn require_program(
    path: &Path,
    policy: &ValidatedPolicy,
    build_hook: Option<PinnedBuildHook<'_>>,
) -> Result<bool, SandboxError> {
    let staged = match build_hook {
        Some(hook) => build_hook::admit(path, policy, hook)?,
        None => false,
    };
    // The profile denies exec beneath every writable path, even one that is
    // also covered by a read root. Fail before launch instead.
    if !staged
        && policy
            .write_paths()
            .iter()
            .any(|write| path.starts_with(write))
    {
        return Err(denied("child executable is inside a writable sandbox path"));
    }
    let accessible = staged
        || SYSTEM_READS
            .iter()
            .map(Path::new)
            .chain(policy.read_paths().iter().map(PathBuf::as_path))
            .any(|root| path.starts_with(root));
    if !accessible
        || policy
            .reserved_owner_paths()
            .iter()
            .any(|owner| path.starts_with(owner))
    {
        return Err(denied(
            "child executable is outside the approved sandbox roots",
        ));
    }
    let info = path_info(path)?;
    if info.kind != FileKind::Regular || info.mode & 0o111 == 0 {
        return Err(denied("child executable is unavailable"));
    }
    Ok(staged)
}

fn path_info(path: &Path) -> Result<FileInfo, SandboxError> {
    literal(path)?;
    if path
        .components()
        .any(|component| matches!(component, std::path::Component::ParentDir))
    {
        return Err(denied("Seatbelt path must be canonical"));
    }
    let parent = path
        .parent()
        .ok_or_else(|| denied("Seatbelt path must have a parent"))?;
    let leaf = path
        .file_name()
        .and_then(|leaf| leaf.to_str())
        .ok_or_else(|| denied("Seatbelt path must have a file name"))?;
    let root = Root::open(parent, true, None)
        .map_err(|_| denied("Seatbelt path parent is unavailable"))?;
    root.stat_at(leaf)
        .map(|stat| stat.info)
        .map_err(|_| denied("Seatbelt path is unavailable"))
}

fn private_directories(policy: &ValidatedPolicy, create: bool) -> Result<(), SandboxError> {
    let state = Root::open(policy.state_dir(), true, None)
        .map_err(|_| denied("sandbox state directory is unavailable"))?;
    let state_info = state
        .stat_at("")
        .map_err(|_| denied("cannot inspect sandbox state directory"))?
        .info;
    let euid = current_euid();
    if state_info.kind != FileKind::Directory
        || state_info.uid != euid
        || state_info.mode & 0o022 != 0
    {
        return Err(denied("sandbox state directory is not owner-controlled"));
    }
    for leaf in ["home", "tmp"] {
        match state.stat_at(leaf) {
            Ok(_) => {}
            Err(FsafeError::Io { source, .. })
                if create && source.kind() == std::io::ErrorKind::NotFound =>
            {
                match state.mkdir_at(leaf, 0o700) {
                    Ok(()) | Err(FsafeError::AlreadyExists) => {}
                    Err(_) => return Err(denied("cannot create private sandbox directory")),
                }
            }
            Err(_) => return Err(denied("cannot inspect private sandbox directory")),
        }
        let directory = state
            .open_dir(leaf)
            .map_err(|_| denied("cannot pin private sandbox directory"))?;
        let stat = directory
            .stat_at("")
            .map_err(|_| denied("cannot inspect private sandbox directory"))?;
        noko_fsafe::check_owner_policy(&stat.info, &OWNER_DIRECTORY, euid)
            .map_err(|_| denied("sandbox home and temporary directories must be private"))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests;
