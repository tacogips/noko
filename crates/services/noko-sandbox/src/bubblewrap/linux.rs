use std::{
    fs,
    io::ErrorKind,
    os::{fd::OwnedFd, unix::fs::MetadataExt},
    path::{Component, Path, PathBuf},
};

use noko_fsafe::{FileKind, FsafeError, Identity, OwnerCheck, Root, current_euid};
use noko_procrun::CommandSpec;
use rustix::fs::{FileType, Mode, OFlags, fstat, open, openat};

use super::super::resolver_trust::{EntryFacts, TrustRule, system_uid_min, trusted_chain};
use super::{Access, Mount, build, build_browser, denied, validate_backend};
use crate::{
    HostPaths, PluginRootAccess, SandboxError, SandboxPolicy, ValidatedPolicy,
    policy::validate_with_working_access,
};

const EXECUTABLES: &[&str] = &["/usr/bin/bwrap", "/bin/bwrap"];
const LIBRARY_AND_EXECUTABLE_DIRS: &[&str] = &[
    "/usr/bin",
    "/usr/sbin",
    "/usr/lib",
    "/usr/lib64",
    "/usr/lib32",
    "/usr/libx32",
    "/bin",
    "/sbin",
    "/lib",
    "/lib64",
    "/lib32",
    "/libx32",
];
const BROWSER_FONT_ENTRIES: &[&str] = &["/etc/fonts", "/usr/share/fontconfig", "/usr/share/fonts"];
const SYSTEM_ENTRIES: &[&str] = &[
    "/etc/ld.so.cache",
    "/etc/hosts",
    "/etc/nsswitch.conf",
    "/etc/resolv.conf",
    "/etc/ssl/certs",
    "/etc/pki/ca-trust",
];

pub(crate) fn prepare(
    requested: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    access: PluginRootAccess,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    prepare_with_filter(requested, host, command, access, false)
}

pub(crate) fn prepare_browser(
    requested: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    access: PluginRootAccess,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    prepare_with_filter(requested, host, command, access, true)
}

fn prepare_with_filter(
    requested: &SandboxPolicy,
    host: &HostPaths,
    command: CommandSpec,
    access: PluginRootAccess,
    browser: bool,
) -> Result<(CommandSpec, ValidatedPolicy), SandboxError> {
    validate_backend(requested.backend)?;
    let executable = EXECUTABLES
        .iter()
        .find_map(|path| {
            let physical = fs::canonicalize(path).ok()?;
            if !EXECUTABLES
                .iter()
                .any(|expected| physical == Path::new(expected))
            {
                return None;
            }
            let info = trusted_metadata(&physical, TrustRule::RootOnly)?;
            (info.is_file() && info.mode() & 0o111 != 0 && info.mode() & 0o6000 == 0)
                .then_some(physical)
        })
        .ok_or_else(|| denied("trusted Bubblewrap executable is unavailable"))?;
    let admitted = validate_with_working_access(requested, host, access)?;
    private_dirs(&admitted)?;
    let admitted = validate_with_working_access(requested, host, access)?;
    let mounts = system_mounts(browser)?;
    let mut invocation = if browser {
        build_browser(command, &executable, &admitted, mounts)?
    } else {
        build(command, &executable, &admitted, mounts)?
    };
    invocation.command.extra_files.push(
        super::super::seccomp::seccomp_file(admitted.ipc(), browser)
            .map_err(|_| denied("Bubblewrap seccomp descriptor is unavailable"))?,
    );
    for mount in invocation.mounts {
        invocation.command.extra_files.push(pin_mount(&mount)?);
    }
    Ok((invocation.command, admitted))
}

fn pin_mount(mount: &Mount) -> Result<OwnedFd, SandboxError> {
    let root_flags = OFlags::PATH | OFlags::CLOEXEC | OFlags::NOFOLLOW;
    let unavailable = || denied("cannot pin Bubblewrap mount source");
    let mut fd =
        open("/", root_flags | OFlags::DIRECTORY, Mode::empty()).map_err(|_| unavailable())?;
    let mut parts = mount
        .source
        .strip_prefix("/")
        .map_err(|_| unavailable())?
        .components()
        .peekable();
    while let Some(component) = parts.next() {
        let Component::Normal(part) = component else {
            return Err(unavailable());
        };
        let flags = if parts.peek().is_some() {
            root_flags | OFlags::DIRECTORY
        } else {
            root_flags
        };
        fd = openat(&fd, part, flags, Mode::empty()).map_err(|_| unavailable())?;
    }
    let stat = fstat(&fd).map_err(|_| unavailable())?;
    let identity = Identity {
        dev: stat.st_dev,
        ino: stat.st_ino,
    };
    if identity != mount.identity
        || !matches!(
            FileType::from_raw_mode(stat.st_mode),
            FileType::Directory | FileType::RegularFile | FileType::Socket
        )
    {
        return Err(denied("Bubblewrap mount source changed after admission"));
    }
    Ok(fd)
}

fn trusted_metadata(path: &Path, rule: TrustRule) -> Option<fs::Metadata> {
    trusted_chain(path, rule, |entry| {
        let metadata = fs::symlink_metadata(entry).ok()?;
        let facts = EntryFacts {
            uid: metadata.uid(),
            mode: metadata.mode(),
            is_dir: metadata.is_dir(),
            is_symlink: metadata.is_symlink(),
        };
        Some((facts, metadata))
    })
}

fn system_mounts(browser: bool) -> Result<Vec<Mount>, SandboxError> {
    let mut mounts = Vec::new();
    let browser_entries = if browser { BROWSER_FONT_ENTRIES } else { &[] };
    for raw in LIBRARY_AND_EXECUTABLE_DIRS
        .iter()
        .chain(SYSTEM_ENTRIES)
        .chain(browser_entries)
    {
        let destination = PathBuf::from(raw);
        let source = match fs::canonicalize(&destination) {
            Ok(source) => source,
            Err(error) if error.kind() == ErrorKind::NotFound => continue,
            Err(_) => return Err(denied("cannot resolve Bubblewrap system entry")),
        };
        let expected_alias = if LIBRARY_AND_EXECUTABLE_DIRS.contains(raw) {
            source == Path::new("/usr").join(destination.strip_prefix("/").unwrap_or(&destination))
        } else if *raw == "/etc/resolv.conf" {
            [
                "/run/systemd/resolve/resolv.conf",
                "/run/systemd/resolve/stub-resolv.conf",
                "/run/NetworkManager/resolv.conf",
            ]
            .iter()
            .any(|candidate| source == Path::new(candidate))
        } else if *raw == "/etc/ssl/certs" {
            source == Path::new("/etc/pki/tls/certs")
        } else {
            false
        };
        if source != destination && !expected_alias {
            return Err(denied(
                "Bubblewrap system entry resolves outside trusted roots",
            ));
        }
        let rule = TrustRule::select(&destination, &source, system_uid_min(), current_euid());
        let metadata = trusted_metadata(&source, rule)
            .ok_or_else(|| denied("Bubblewrap system entry is not trusted"))?;
        if !metadata.is_dir() && !metadata.is_file() {
            return Err(denied("Bubblewrap system entry has an invalid file type"));
        }
        mounts.push(Mount {
            source,
            destination,
            access: Access::ReadOnly,
            identity: Identity {
                dev: metadata.dev(),
                ino: metadata.ino(),
            },
        });
    }
    Ok(mounts)
}

fn private_dirs(policy: &ValidatedPolicy) -> Result<(), SandboxError> {
    let state = Root::open(policy.state_dir(), true, None)
        .map_err(|_| denied("sandbox state directory is unavailable"))?;
    let info = state
        .stat_at("")
        .map_err(|_| denied("cannot inspect sandbox state directory"))?
        .info;
    let euid = current_euid();
    if info.kind != FileKind::Directory || info.uid != euid || info.mode & 0o022 != 0 {
        return Err(denied("sandbox state directory is not owner-controlled"));
    }
    let check = OwnerCheck {
        want_dir: true,
        require_single_link: false,
        allowed_perm: Some(0o700),
    };
    for name in ["home", "tmp"] {
        match state.mkdir_at(name, 0o700) {
            Ok(()) | Err(FsafeError::AlreadyExists) => {}
            Err(_) => return Err(denied("cannot create private sandbox directory")),
        }
        let directory = state
            .open_dir(name)
            .map_err(|_| denied("cannot pin private sandbox directory"))?;
        let stat = directory
            .stat_at("")
            .map_err(|_| denied("cannot inspect private sandbox directory"))?;
        noko_fsafe::check_owner_policy(&stat.info, &check, euid)
            .map_err(|_| denied("sandbox home and temporary directories must be private"))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::validate_sandbox_policy;

    #[test]
    fn pin_accepts_only_the_admitted_mount_identity_and_rejects_links() {
        let base = tempfile::tempdir().unwrap();
        let source = base.path().join("credential");
        fs::write(&source, b"invented fixture").unwrap();
        let metadata = fs::symlink_metadata(&source).unwrap();
        let mount = Mount {
            source: source.clone(),
            destination: source.clone(),
            access: Access::ReadOnly,
            identity: Identity {
                dev: metadata.dev(),
                ino: metadata.ino(),
            },
        };
        let original = pin_mount(&mount).unwrap();
        let moved = base.path().join("moved");
        fs::rename(&source, &moved).unwrap();
        fs::write(&source, b"invented fixture").unwrap();
        assert!(pin_mount(&mount).is_err());
        fs::remove_file(&source).unwrap();
        std::os::unix::fs::symlink(&moved, &source).unwrap();
        assert!(pin_mount(&mount).is_err());
        assert_eq!(fstat(original).unwrap().st_ino, metadata.ino());
    }

    #[test]
    fn browser_fonts_are_read_only_and_excluded_from_generic_mounts() {
        let generic = system_mounts(false).unwrap();
        let browser = system_mounts(true).unwrap();
        for path in BROWSER_FONT_ENTRIES {
            assert!(
                !generic
                    .iter()
                    .any(|mount| mount.destination == Path::new(path))
            );
            if Path::new(path).exists() {
                let mount = browser
                    .iter()
                    .find(|mount| mount.destination == Path::new(path))
                    .unwrap();
                assert!(mount.access == Access::ReadOnly);
                assert!(pin_mount(mount).is_ok());
            }
        }
    }

    #[test]
    fn systemd_resolver_target_is_mounted_read_only_and_pinnable() {
        let destination = Path::new("/etc/resolv.conf");
        let Ok(source) = fs::canonicalize(destination) else {
            return;
        };
        if !source.starts_with("/run/systemd/resolve") {
            return;
        }
        let mounts = system_mounts(false).unwrap();
        let mount = mounts
            .iter()
            .find(|mount| mount.destination == destination)
            .unwrap();
        assert_eq!(mount.source, source);
        assert!(mount.access == Access::ReadOnly);
        assert!(pin_mount(mount).is_ok());
    }

    #[test]
    fn existing_private_runtime_directories_are_revalidated_on_reuse() {
        use std::os::unix::fs::PermissionsExt;

        let base = tempfile::tempdir().unwrap();
        let host = HostPaths {
            app_root: base.path().join("app"),
            owner_home: base.path().join("owner"),
            state_dir: base.path().join("state"),
        };
        let working_dir = base.path().join("work");
        for path in [
            &host.app_root,
            &host.owner_home,
            &host.state_dir,
            &working_dir,
        ] {
            fs::create_dir(path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let request = SandboxPolicy {
            backend: crate::SandboxBackend::Bubblewrap,
            ipc: crate::SandboxIpcProfile::GeneralCommand,
            network: crate::NetworkPolicy::Denied,
            working_dir,
            read_paths: Vec::new(),
            write_paths: Vec::new(),
            deny_write_paths: Vec::new(),
            credential_paths: Vec::new(),
            environment: Default::default(),
        };
        private_dirs(&validate_sandbox_policy(&request, &host).unwrap()).unwrap();
        let admitted = validate_sandbox_policy(&request, &host).unwrap();
        private_dirs(&admitted).unwrap();
        fs::set_permissions(admitted.home_dir(), fs::Permissions::from_mode(0o770)).unwrap();
        assert!(private_dirs(&admitted).is_err());
    }
}
