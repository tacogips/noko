//! Host-side observation of repository layout and local configuration.
//!
//! Revalidation detects changes; it does not exclude concurrent same-UID writers.
use noko_fsafe::{FileInfo, FileKind, FsafeError, Identity, Root, current_euid};
use ring::digest::{SHA256, digest};
use std::path::{Path, PathBuf};

const MAX_CONFIG: u64 = 64 * 1024;

/// Host-resolved layout, bound to the grant and filesystem entries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepositoryLayout {
    top_level: PathBuf,
    git_dir: PathBuf,
    common_dir: PathBuf,
    state: Vec<(PathBuf, Identity)>,
    absent_state: Vec<PathBuf>,
    bindings: Vec<(PathBuf, Identity, Vec<u8>)>,
    directories: Vec<(PathBuf, Identity)>,
}

/// A snapshot of the admitted configuration and forbidden paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigBinding {
    layout: RepositoryLayout,
    files: Vec<(PathBuf, FileInfo, [u8; 32], usize)>,
    absent: Vec<PathBuf>,
}

fn invalid() -> FsafeError {
    FsafeError::InvalidPath
}

fn entry(path: &Path) -> Result<(Root, String), FsafeError> {
    let parent = path.parent().ok_or_else(invalid)?;
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(invalid)?;
    Ok((Root::open(parent, true, None)?, name.to_owned()))
}
fn absent(path: &Path) -> Result<(), FsafeError> {
    let (root, name) = entry(path)?;
    match root.stat_at(&name) {
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(())
        }
        Ok(_) => Err(invalid()),
        Err(e) => Err(e),
    }
}
fn safe_info(info: FileInfo, kind: FileKind, owner_only: bool) -> Result<(), FsafeError> {
    if info.kind != kind {
        return Err(invalid());
    }
    if info.uid != current_euid() && (owner_only || info.uid != 0) {
        return Err(FsafeError::NotOwner);
    }
    if info.mode & 0o022 != 0 {
        return Err(FsafeError::PermissiveMode);
    }
    if kind == FileKind::Regular && info.nlink != 1 {
        return Err(FsafeError::HardLinked);
    }
    Ok(())
}
fn trusted_dirs(path: &Path, records: &mut Vec<(PathBuf, Identity)>) -> Result<(), FsafeError> {
    if !path.is_absolute() {
        return Err(invalid());
    }
    for dir in path.ancestors() {
        let root = Root::open(dir, true, None)?;
        let info = root.stat_at("")?.info;
        safe_info(info, FileKind::Directory, false)?;
        if root.identity() != info.identity {
            return Err(FsafeError::IdentityChanged);
        }
        records.push((dir.to_owned(), info.identity));
    }
    Ok(())
}
fn read_bound(path: &Path, max: u64) -> Result<(FileInfo, Vec<u8>), FsafeError> {
    let (root, name) = entry(path)?;
    let info = root.stat_at(&name)?.info;
    safe_info(info, FileKind::Regular, true)?;
    let bytes = root.read_file_at_identity(&name, max, info.identity)?;
    // Recheck metadata as well as the descriptor identity.
    if root.stat_at(&name)?.info != info {
        return Err(FsafeError::IdentityChanged);
    }
    Ok((info, bytes))
}
fn target(base: &Path, bytes: &[u8], prefix: &str) -> Result<PathBuf, FsafeError> {
    let text = std::str::from_utf8(bytes).map_err(|_| invalid())?;
    let text = text.strip_suffix('\n').unwrap_or(text);
    let text = text.strip_prefix(prefix).ok_or_else(invalid)?;
    if text.is_empty() || text.contains(['\n', '\r', '\0']) {
        return Err(invalid());
    }
    let path = Path::new(text);
    let path = if path.is_absolute() {
        path.to_owned()
    } else {
        base.join(path)
    };
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            std::path::Component::RootDir => normalized.push("/"),
            std::path::Component::Normal(value) => normalized.push(value),
            std::path::Component::CurDir => (),
            std::path::Component::ParentDir if normalized.pop() => (),
            _ => return Err(invalid()),
        }
    }
    // Verify every intermediate component without following symlinks.
    let (root, name) = entry(&normalized)?;
    let _ = root.stat_at(&name)?;
    Ok(normalized)
}
impl RepositoryLayout {
    /// Resolve and bind a worktree to the exact granted worktree and common directory.
    pub fn admit(top_level: &Path, granted_common: &Path) -> Result<Self, FsafeError> {
        if !top_level.is_absolute() || !granted_common.is_absolute() {
            return Err(invalid());
        }
        let mut directories = Vec::new();
        trusted_dirs(top_level, &mut directories)?;
        let dotgit = top_level.join(".git");
        let (root, name) = entry(&dotgit)?;
        let info = root.stat_at(&name)?.info;
        let mut bindings = Vec::new();
        let git_dir = match info.kind {
            FileKind::Directory => dotgit.clone(),
            FileKind::Regular => {
                let (id, bytes) = read_bound(&dotgit, 4096)?;
                let path = target(top_level, &bytes, "gitdir: ")?;
                bindings.push((dotgit.clone(), id.identity, bytes));
                let back = path.join("gitdir");
                let (id, bytes) = read_bound(&back, 4096)?;
                if target(&path, &bytes, "")? != dotgit {
                    return Err(invalid());
                }
                bindings.push((back, id.identity, bytes));
                path
            }
            _ => return Err(invalid()),
        };
        trusted_dirs(&git_dir, &mut directories)?;
        let common_dir = if git_dir == dotgit {
            git_dir.clone()
        } else {
            let link = git_dir.join("commondir");
            let (id, bytes) = read_bound(&link, 4096)?;
            let common = target(&git_dir, &bytes, "")?;
            bindings.push((link, id.identity, bytes));
            common
        };
        if common_dir != granted_common {
            return Err(invalid());
        }
        trusted_dirs(&common_dir, &mut directories)?;
        let mut state = Vec::new();
        for path in [
            common_dir.join("objects"),
            common_dir.join("refs"),
            common_dir.join("refs/heads"),
        ] {
            let root = Root::open(&path, true, None)?;
            let info = root.stat_at("")?.info;
            safe_info(info, FileKind::Directory, false)?;
            state.push((path, info.identity));
        }
        let head = git_dir.join("HEAD");
        let (root, name) = entry(&head)?;
        let info = root.stat_at(&name)?.info;
        safe_info(info, FileKind::Regular, false)?;
        state.push((head, info.identity));
        let packed = common_dir.join("packed-refs");
        let mut absent_state = Vec::new();
        match absent(&packed) {
            Ok(()) => absent_state.push(packed),
            Err(FsafeError::InvalidPath) => {
                let (root, name) = entry(&packed)?;
                let info = root.stat_at(&name)?.info;
                safe_info(info, FileKind::Regular, false)?;
                state.push((packed, info.identity));
            }
            Err(e) => return Err(e),
        }
        Ok(Self {
            state,
            absent_state,
            top_level: top_level.to_owned(),
            git_dir,
            common_dir,
            bindings,
            directories,
        })
    }
    /// The granted worktree path.
    pub fn top_level(&self) -> &Path {
        &self.top_level
    }
    /// The per-worktree Git directory.
    pub fn git_dir(&self) -> &Path {
        &self.git_dir
    }
    /// The granted common Git directory.
    pub fn common_dir(&self) -> &Path {
        &self.common_dir
    }
    /// Check that the observed layout and its trust conditions still match.
    pub fn require_current(&self) -> Result<(), FsafeError> {
        if Self::admit(&self.top_level, &self.common_dir)? != *self {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
}

/// Validate the intentionally narrow, unambiguous subset of Git configuration.
/// Returns whether worktree-specific configuration is enabled.
pub fn admit_local_config(bytes: &[u8]) -> Result<bool, FsafeError> {
    Ok(parse_config(bytes)?.0)
}

fn parse_config(bytes: &[u8]) -> Result<(bool, bool), FsafeError> {
    let text = std::str::from_utf8(bytes).map_err(|_| invalid())?;
    if !text.is_ascii() || text.contains(['\0', '\r', '\\']) {
        return Err(invalid());
    }
    let mut section = String::new();
    let mut worktree = false;
    let mut seen_worktree = false;
    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            continue;
        }
        if line.starts_with('[') {
            let inner = line
                .strip_prefix('[')
                .and_then(|s| s.strip_suffix(']'))
                .ok_or_else(invalid)?;
            let mut parts = inner.splitn(2, ' ');
            section = parts.next().ok_or_else(invalid)?.to_ascii_lowercase();
            let subsection = if let Some(s) = parts.next() {
                let s = s.trim();
                let name = s
                    .strip_prefix('"')
                    .and_then(|s| s.strip_suffix('"'))
                    .ok_or_else(invalid)?;
                if name.is_empty() || name.contains('"') {
                    return Err(invalid());
                }
                true
            } else {
                false
            };
            if !matches!(
                section.as_str(),
                "core" | "extensions" | "remote" | "branch" | "user"
            ) || subsection != matches!(section.as_str(), "remote" | "branch")
            {
                return Err(invalid());
            }
            continue;
        }
        let (key, value) = line.split_once('=').ok_or_else(invalid)?;
        let key = key.trim().to_ascii_lowercase();
        let value = value.trim();
        if value.contains(['#', ';', '"']) {
            return Err(invalid());
        }
        match (section.as_str(), key.as_str()) {
            ("core", "repositoryformatversion") if matches!(value, "0" | "1") => (),
            ("core", "bare") if value.eq_ignore_ascii_case("false") => (),
            (
                "core",
                "filemode" | "logallrefupdates" | "ignorecase" | "precomposeunicode" | "symlinks"
                | "autocrlf",
            ) if matches!(
                value.to_ascii_lowercase().as_str(),
                "true" | "false" | "input"
            ) => {}
            ("extensions", "objectformat") if matches!(value, "sha1" | "sha256") => (),
            ("extensions", "refstorage") if value == "files" => (),
            ("extensions", "worktreeconfig")
                if !seen_worktree
                    && matches!(value.to_ascii_lowercase().as_str(), "true" | "false") =>
            {
                seen_worktree = true;
                worktree = value.eq_ignore_ascii_case("true");
            }
            ("remote", "url" | "fetch" | "pushurl")
            | ("branch", "remote" | "merge" | "rebase")
            | ("user", "name" | "email")
                if !value.is_empty() => {}
            _ => return Err(invalid()),
        }
    }
    Ok((worktree, seen_worktree))
}
impl ConfigBinding {
    /// Stable fingerprint of admitted local configuration, including file identities.
    pub fn capability_fingerprint(&self) -> Result<String, FsafeError> {
        self.require_current()?;
        let files: Vec<_> = self
            .files
            .iter()
            .map(|(path, info, hash, len)| {
                (
                    path,
                    info.identity.dev,
                    info.identity.ino,
                    info.size,
                    info.mode,
                    info.uid,
                    info.nlink,
                    hash,
                    len,
                )
            })
            .collect();
        let bytes = serde_json::to_vec(&("noko-git-config-v1", files, &self.absent))
            .map_err(|_| FsafeError::InvalidPath)?;
        Ok(crate::commit::digest(&bytes))
    }
    /// Admit configuration without launching a process.
    pub fn admit(layout: &RepositoryLayout) -> Result<Self, FsafeError> {
        layout.require_current()?;
        let mut files = Vec::new();
        let mut missing = vec![
            layout.common_dir.join("objects/info/alternates"),
            layout.common_dir.join("info/grafts"),
            layout.common_dir.join("shallow"),
            layout.common_dir.join("commondir"),
        ];
        if layout.git_dir != layout.common_dir {
            missing.push(layout.git_dir.join("config"));
        }
        for path in &missing {
            absent(path)?;
        }
        let config = layout.common_dir.join("config");
        let (id, bytes) = read_bound(&config, MAX_CONFIG)?;
        let enabled = admit_local_config(&bytes)?;
        let hash: [u8; 32] = digest(&SHA256, &bytes)
            .as_ref()
            .try_into()
            .map_err(|_| invalid())?;
        files.push((config, id, hash, bytes.len()));
        let worktree = layout.git_dir.join("config.worktree");
        if enabled {
            // An enabled extension permits an absent worktree file as well.
            match absent(&worktree) {
                Ok(()) => missing.push(worktree),
                Err(FsafeError::InvalidPath) => {
                    let (id, bytes) = read_bound(&worktree, MAX_CONFIG)?;
                    if parse_config(&bytes)?.1 {
                        return Err(invalid());
                    }
                    let hash = digest(&SHA256, &bytes)
                        .as_ref()
                        .try_into()
                        .map_err(|_| invalid())?;
                    files.push((worktree, id, hash, bytes.len()));
                }
                Err(e) => return Err(e),
            }
        } else {
            absent(&worktree)?;
            missing.push(worktree);
        }
        layout.require_current()?;
        Ok(Self {
            layout: layout.clone(),
            files,
            absent: missing,
        })
    }
    /// Detect replacement, content changes and newly present forbidden paths.
    /// This observation does not prevent a concurrent writer from changing paths after the check.
    pub fn require_current(&self) -> Result<(), FsafeError> {
        if Self::admit(&self.layout)? != *self {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    fn fixture() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let repo = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(3)
            .unwrap();
        let tmp = tempfile::tempdir_in(repo.join("target")).unwrap();
        let top = tmp.path().join("work");
        let git = top.join(".git");
        fs::create_dir_all(git.join("objects/info")).unwrap();
        fs::create_dir_all(git.join("info")).unwrap();
        fs::create_dir_all(git.join("refs/heads")).unwrap();
        fs::write(git.join("HEAD"), "ref: refs/heads/main\n").unwrap();
        fs::write(git.join("config"), b"[core]\n repositoryformatversion = 0\n filemode = true\n bare = false\n logallrefupdates = true\n").unwrap();
        (tmp, top, git)
    }
    fn capture(top: &Path, common: &Path) -> Result<ConfigBinding, FsafeError> {
        ConfigBinding::admit(&RepositoryLayout::admit(top, common)?)
    }
    #[test]
    fn normal_and_sha256_and_replacement() {
        let (_tmp, top, git) = fixture();
        fs::write(
            git.join("config"),
            b"[core]\nrepositoryformatversion=1\nbare=false\n[extensions]\nobjectformat=sha256\n",
        )
        .unwrap();
        let binding = capture(&top, &git).unwrap();
        binding.require_current().unwrap();
        let bytes = fs::read(git.join("config")).unwrap();
        fs::write(git.join("replacement"), bytes).unwrap();
        fs::rename(git.join("replacement"), git.join("config")).unwrap();
        assert!(binding.require_current().is_err());
    }
    #[test]
    fn linked_worktree_and_backpointer() {
        let (_tmp, top, common) = fixture();
        let linked = top.parent().unwrap().join("linked");
        fs::create_dir(&linked).unwrap();
        let gitdir = common.join("worktrees/linked");
        fs::create_dir_all(&gitdir).unwrap();
        fs::write(gitdir.join("HEAD"), "ref: refs/heads/linked\n").unwrap();
        fs::write(
            linked.join(".git"),
            format!("gitdir: {}\n", gitdir.display()),
        )
        .unwrap();
        fs::write(
            gitdir.join("gitdir"),
            format!("{}\n", linked.join(".git").display()),
        )
        .unwrap();
        fs::write(gitdir.join("commondir"), "../..\n").unwrap();
        fs::write(
            common.join("config"),
            "[core]\nrepositoryformatversion=1\nbare=false\n[extensions]\nworktreeConfig=true\n",
        )
        .unwrap();
        fs::write(gitdir.join("config.worktree"), "[core]\nfilemode=true\n").unwrap();
        capture(&linked, &common)
            .unwrap()
            .require_current()
            .unwrap();
        fs::write(
            gitdir.join("config.worktree"),
            "[extensions]\nworktreeConfig=false\n",
        )
        .unwrap();
        assert!(capture(&linked, &common).is_err());
        fs::write(gitdir.join("config.worktree"), "[core]\nfilemode=true\n").unwrap();
        fs::write(gitdir.join("config"), "[core]\nbare=false\n").unwrap();
        assert!(capture(&linked, &common).is_err());
        fs::remove_file(gitdir.join("config")).unwrap();
        assert!(RepositoryLayout::admit(&linked, &gitdir).is_err());
        fs::write(
            gitdir.join("gitdir"),
            format!("{}\n", top.join(".git").display()),
        )
        .unwrap();
        assert!(capture(&linked, &common).is_err());
    }
    #[test]
    fn rejects_unsupported_configuration() {
        for config in [
            "[include]\npath=x",
            "[includeIf \"gitdir:x\"]\npath=x",
            "[filter \"x\"]\nclean=x",
            "[core]\nworktree=x",
            "[core]\nfsmonitor=x",
            "[extensions]\nrefstorage=reftable",
            "[core]\nunknown=x",
            "[core]\nbare=true",
        ] {
            assert!(admit_local_config(config.as_bytes()).is_err(), "{config}");
        }
    }
    #[test]
    fn rejects_unsafe_files_and_forbidden_entries() {
        let (_tmp, top, git) = fixture();
        let config = git.join("config");
        fs::set_permissions(&config, fs::Permissions::from_mode(0o664)).unwrap();
        assert!(capture(&top, &git).is_err());
        fs::set_permissions(&config, fs::Permissions::from_mode(0o600)).unwrap();
        fs::hard_link(&config, git.join("extra")).unwrap();
        assert!(capture(&top, &git).is_err());
        fs::remove_file(git.join("extra")).unwrap();
        fs::rename(&config, git.join("real-config")).unwrap();
        symlink("real-config", &config).unwrap();
        assert!(capture(&top, &git).is_err());
        fs::remove_file(&config).unwrap();
        fs::rename(git.join("real-config"), &config).unwrap();
        for name in [
            "objects/info/alternates",
            "info/grafts",
            "shallow",
            "commondir",
            "config.worktree",
        ] {
            let binding = capture(&top, &git).unwrap();
            fs::write(git.join(name), "x").unwrap();
            assert!(binding.require_current().is_err(), "{name}");
            assert!(capture(&top, &git).is_err(), "{name}");
            fs::remove_file(git.join(name)).unwrap();
        }
    }
}
