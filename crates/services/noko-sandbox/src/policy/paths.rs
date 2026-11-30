use std::path::{Component, Path, PathBuf};

use noko_fsafe::{FileKind, FsafeError, Identity, Root, realpath_longest_prefix, split_leaf};

use super::{SandboxError, denied};

#[derive(Clone)]
pub(super) struct AdmittedPath {
    pub(super) logical: PathBuf,
    pub(super) physical: PathBuf,
    pub(super) identity: Option<Identity>,
}

#[derive(Clone, Copy)]
pub(super) enum Requirement {
    Directory,
    DirectoryOrMissing,
    Entry,
    EntryOrMissing,
    Socket,
}

pub(super) fn admit(path: &Path, requirement: Requirement) -> Result<AdmittedPath, SandboxError> {
    let logical = clean_path(path)?;
    let shared = system_alias(&logical)?;
    let filesystem = Root::open(Path::new("/"), true, None)
        .map_err(|_| denied("cannot pin the filesystem root"))?;
    let relative = relative(&shared)?;
    let (parent, name) = split_leaf(relative).map_err(|_| denied("invalid sandbox path"))?;
    let mut current = filesystem;
    let mut tail = parent.split('/').filter(|component| !component.is_empty());
    while let Some(component) = tail.next() {
        match current.open_dir(component) {
            Ok(directory) => current = directory,
            Err(error) if may_be_missing(requirement) && not_found(&error) => {
                // lstat distinguishes a genuinely absent component from an
                // existing dangling link or unsuitable file.
                if !current
                    .stat_at(component)
                    .is_err_and(|error| not_found(&error))
                {
                    return Err(denied("sandbox path traverses an invalid component"));
                }
                let mut physical = stable(&current)?.join(component);
                physical.extend(tail);
                physical.push(name);
                return Ok(AdmittedPath {
                    logical,
                    physical: clean_path(&physical)?,
                    identity: None,
                });
            }
            Err(_) => return Err(denied("sandbox path traverses an invalid component")),
        }
    }
    let physical = clean_path(&stable(&current)?.join(&name))?;
    let stat = match current.stat_at(&name) {
        Ok(stat) => stat.info,
        Err(error) if may_be_missing(requirement) && not_found(&error) => {
            return Ok(AdmittedPath {
                logical,
                physical,
                identity: None,
            });
        }
        Err(_) => return Err(denied("required sandbox path is unavailable")),
    };
    let physical = match stat.kind {
        FileKind::Directory if !matches!(requirement, Requirement::Socket) => {
            let dir = current
                .open_dir(&name)
                .map_err(|_| denied("sandbox directory changed"))?;
            if dir.identity() != stat.identity {
                return Err(denied("sandbox directory changed"));
            }
            stable(&dir)?
        }
        FileKind::Regular
            if matches!(
                requirement,
                Requirement::Entry | Requirement::EntryOrMissing
            ) =>
        {
            physical
        }
        FileKind::Special
            if matches!(requirement, Requirement::Socket)
                && is_same_socket(&physical, stat.identity) =>
        {
            physical
        }
        _ => return Err(denied("sandbox path has an invalid file type")),
    };
    Ok(AdmittedPath {
        logical,
        physical: clean_path(&physical)?,
        identity: Some(stat.identity),
    })
}

pub(super) fn reserved(root: &AdmittedPath, suffix: &str) -> Result<AdmittedPath, SandboxError> {
    let logical = clean_path(&root.logical.join(suffix))?;
    let mut candidate = root.physical.clone();
    for component in suffix.split('/') {
        candidate.push(component);
        match std::fs::symlink_metadata(&candidate) {
            Ok(metadata) if metadata.is_symlink() => {
                // Do not guess the owner path when a trusted alias is dangling.
                std::fs::canonicalize(&candidate)
                    .map_err(|_| denied("cannot resolve reserved host path"))?;
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err(denied("cannot inspect reserved host path")),
        }
    }
    let physical = realpath_longest_prefix(&candidate)
        .map_err(|_| denied("cannot resolve reserved host path"))?;
    let physical = clean_path(&physical)?;
    // The trusted reservation can be absent. If its target exists, record
    // its inode as well as both path spellings.
    let identity = metadata_identity(&physical)?;
    Ok(AdmittedPath {
        logical,
        physical,
        identity,
    })
}

pub(super) fn overlaps(left: &AdmittedPath, right: &AdmittedPath) -> bool {
    (left.identity.is_some() && left.identity == right.identity)
        || [&left.logical, &left.physical].into_iter().any(|a| {
            [&right.logical, &right.physical]
                .into_iter()
                .any(|b| a.starts_with(b) || b.starts_with(a))
        })
}

fn clean_path(path: &Path) -> Result<PathBuf, SandboxError> {
    let text = path
        .to_str()
        .ok_or_else(|| denied("sandbox path is not valid UTF-8"))?;
    if !path.is_absolute()
        || text.bytes().any(|byte| byte < 32 || byte == 127)
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(denied("invalid sandbox path"));
    }
    let path: PathBuf = path.components().collect();
    if path == Path::new("/") {
        return Err(denied("sandbox path cannot be the filesystem root"));
    }
    Ok(path)
}

fn relative(path: &Path) -> Result<&str, SandboxError> {
    path.strip_prefix("/")
        .ok()
        .and_then(Path::to_str)
        .ok_or_else(|| denied("sandbox path is not an absolute UTF-8 path"))
}

fn stable(root: &Root) -> Result<PathBuf, SandboxError> {
    root.require_identity()
        .map_err(|_| denied("sandbox directory changed"))?;
    root.stable_path()
        .map_err(|_| denied("cannot resolve the pinned sandbox directory"))
}

fn not_found(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}

fn may_be_missing(requirement: Requirement) -> bool {
    matches!(
        requirement,
        Requirement::DirectoryOrMissing | Requirement::EntryOrMissing
    )
}

#[cfg(target_os = "macos")]
fn system_alias(path: &Path) -> Result<PathBuf, SandboxError> {
    for alias in ["/var", "/tmp", "/etc"] {
        if let Ok(tail) = path.strip_prefix(alias) {
            let expected = Path::new("/private").join(alias.trim_start_matches('/'));
            let actual = std::fs::canonicalize(alias)
                .map_err(|_| denied("system path alias is unavailable"))?;
            if actual != expected {
                return Err(denied(
                    "system path alias did not resolve to its expected root",
                ));
            }
            return Ok(expected.join(tail));
        }
    }
    Ok(path.to_owned())
}

#[cfg(not(target_os = "macos"))]
#[allow(clippy::unnecessary_wraps)]
fn system_alias(path: &Path) -> Result<PathBuf, SandboxError> {
    Ok(path.to_owned())
}

#[cfg(unix)]
fn metadata_identity(path: &Path) -> Result<Option<Identity>, SandboxError> {
    use std::os::unix::fs::MetadataExt;
    match std::fs::metadata(path) {
        Ok(metadata) => Ok(Some(Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        })),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(denied("cannot inspect reserved host path")),
    }
}

#[cfg(not(unix))]
fn metadata_identity(_path: &Path) -> Result<Option<Identity>, SandboxError> {
    Err(denied("sandbox paths are unsupported on this host"))
}

#[cfg(unix)]
fn is_same_socket(path: &Path, identity: Identity) -> bool {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    std::fs::symlink_metadata(path).is_ok_and(|metadata| {
        metadata.file_type().is_socket()
            && metadata.dev() == identity.dev
            && metadata.ino() == identity.ino
    })
}

#[cfg(not(unix))]
fn is_same_socket(_path: &Path, _identity: Identity) -> bool {
    false
}
