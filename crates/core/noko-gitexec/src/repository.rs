use noko_fsafe::{FileKind, FsafeError, Identity, Root};
use std::path::{Path, PathBuf};

/// Paths returned by confined Git discovery, with absolute canonical paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepositoryPaths {
    pub top_level: PathBuf,
    pub git_dir: PathBuf,
    pub common_dir: PathBuf,
    pub objects: PathBuf,
    pub index: PathBuf,
    pub object_format: String,
}

/// Filesystem identity and discovery binding for a repository.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepositoryIdentity {
    pub paths: RepositoryPaths,
    worktree: Identity,
    discovery: Identity,
    discovery_bytes: Option<Vec<u8>>,
    backpointer: Option<(Identity, Vec<u8>)>,
    common_link: Option<(Identity, Vec<u8>)>,
    git_dir: Identity,
    common_dir: Identity,
    objects: Identity,
    trusted: Option<(crate::RepositoryLayout, crate::ConfigBinding)>,
}

impl RepositoryIdentity {
    /// Fingerprint every admitted repository binding for capability reservation.
    pub fn capability_fingerprint(&self) -> Result<String, FsafeError> {
        self.require_current()?;
        let id = |value: Identity| (value.dev, value.ino);
        let link = |value: &Option<(Identity, Vec<u8>)>| {
            value
                .as_ref()
                .map(|(identity, bytes)| (id(*identity), bytes.clone()))
        };
        let config = self
            .trusted
            .as_ref()
            .map(|(_, config)| config.capability_fingerprint())
            .transpose()?;
        let bytes = serde_json::to_vec(&(
            "noko-git-repository-v1",
            (
                &self.paths.top_level,
                &self.paths.git_dir,
                &self.paths.common_dir,
                &self.paths.objects,
                &self.paths.index,
                &self.paths.object_format,
            ),
            (
                id(self.worktree),
                id(self.discovery),
                &self.discovery_bytes,
                link(&self.backpointer),
                link(&self.common_link),
            ),
            (id(self.git_dir), id(self.common_dir), id(self.objects)),
            config,
        ))
        .map_err(|_| FsafeError::InvalidPath)?;
        Ok(crate::commit::digest(&bytes))
    }
    /// Discover twice with bounded, confined commands run by the caller's custody port.
    /// The port must enforce the supplied deadline and confirm process shutdown.
    pub fn discover(
        granted_root: &Path,
        git: &crate::TrustedGitExecutable,
        hooks: &crate::EmptyHooks,
        deadline: noko_clock::InstantUtc,
        run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<Self, FsafeError> {
        let first = discover_paths(granted_root, None, git, hooks, deadline, run)?;
        let second = discover_paths(granted_root, None, git, hooks, deadline, run)?;
        Self::admit(granted_root, first, second)
    }

    /// Discover only after host-side layout and configuration admission. Each child is
    /// bracketed by revalidation; this detects drift but cannot exclude same-UID writers.
    pub fn discover_trusted(
        layout: &crate::RepositoryLayout,
        config: &crate::ConfigBinding,
        git: &crate::TrustedGitExecutable,
        hooks: &crate::EmptyHooks,
        deadline: noko_clock::InstantUtc,
        run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<Self, FsafeError> {
        layout.require_current()?;
        if crate::ConfigBinding::admit(layout)? != *config {
            return Err(FsafeError::IdentityChanged);
        }
        let first = discover_paths(
            layout.top_level(),
            Some((layout, config)),
            git,
            hooks,
            deadline,
            run,
        )?;
        let second = discover_paths(
            layout.top_level(),
            Some((layout, config)),
            git,
            hooks,
            deadline,
            run,
        )?;
        let mut result = Self::admit(layout.top_level(), first, second)?;
        layout.require_current()?;
        config.require_current()?;
        result.trusted = Some((layout.clone(), config.clone()));
        Ok(result)
    }

    /// Rediscover through the authenticated process port and compare all bindings.
    pub fn revalidate(
        &self,
        git: &crate::TrustedGitExecutable,
        hooks: &crate::EmptyHooks,
        deadline: noko_clock::InstantUtc,
        run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<(), FsafeError> {
        let current = if let Some((layout, config)) = &self.trusted {
            Self::discover_trusted(layout, config, git, hooks, deadline, run)?
        } else {
            Self::discover(&self.paths.top_level, git, hooks, deadline, run)?
        };
        if current != *self {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }

    /// Check two independently acquired Git path discoveries and bind their filesystem entries.
    /// The caller must acquire both discoveries using the admitted Git process and custody policy.
    pub(crate) fn admit(
        granted_root: &Path,
        first: RepositoryPaths,
        second: RepositoryPaths,
    ) -> Result<Self, FsafeError> {
        if first != second {
            return Err(FsafeError::IdentityChanged);
        }
        let first_snapshot = Self::capture(granted_root, first.clone())?;
        let second_snapshot = Self::capture(granted_root, second)?;
        if first_snapshot != second_snapshot {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(first_snapshot)
    }

    pub(crate) fn require_bootstrap(
        &self,
        layout: &crate::RepositoryLayout,
        config: &crate::ConfigBinding,
    ) -> Result<(), FsafeError> {
        self.require_current()?;
        if self.trusted.as_ref() != Some(&(layout.clone(), config.clone())) {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }

    pub(crate) fn common_identity(&self) -> Identity {
        self.common_dir
    }

    /// Revalidate all bound filesystem entries before a Git operation.
    pub fn require_current(&self) -> Result<(), FsafeError> {
        if let Some((layout, config)) = &self.trusted {
            layout.require_current()?;
            config.require_current()?;
        }
        let mut current = Self::capture(&self.paths.top_level, self.paths.clone())?;
        current.trusted = self.trusted.clone();
        if current != *self {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }

    fn capture(granted_root: &Path, paths: RepositoryPaths) -> Result<Self, FsafeError> {
        if !granted_root.is_absolute()
            || paths.top_level != granted_root
            || !matches!(paths.object_format.as_str(), "sha1" | "sha256")
            || paths.index != paths.git_dir.join("index")
            || paths.objects != paths.common_dir.join("objects")
        {
            return Err(FsafeError::InvalidPath);
        }
        for path in [
            &paths.top_level,
            &paths.git_dir,
            &paths.common_dir,
            &paths.objects,
        ] {
            if !path.is_absolute()
                || path.canonicalize().map_err(|source| FsafeError::Io {
                    op: "canonicalize",
                    path: path.display().to_string(),
                    source,
                })? != *path
            {
                return Err(FsafeError::InvalidPath);
            }
        }
        let root = Root::open(granted_root, true, None)?;
        let discovery = root.stat_at(".git")?.info;
        let git = Root::open(&paths.git_dir, true, None)?;
        let common = Root::open(&paths.common_dir, true, None)?;
        let objects = Root::open(&paths.objects, true, None)?;
        let (discovery_bytes, backpointer) = match discovery.kind {
            FileKind::Directory
                if paths.git_dir == granted_root.join(".git")
                    && discovery.identity == git.identity() =>
            {
                (None, None)
            }
            FileKind::Regular if discovery.nlink == 1 => {
                let bytes = root.read_file_at_identity(".git", 4096, discovery.identity)?;
                let text = std::str::from_utf8(&bytes).map_err(|_| FsafeError::InvalidPath)?;
                let value = text
                    .strip_prefix("gitdir: ")
                    .ok_or(FsafeError::InvalidPath)?
                    .trim_end_matches('\n');
                if value.contains(['\n', '\r', '\0'])
                    || resolve(granted_root, value)? != paths.git_dir
                {
                    return Err(FsafeError::InvalidPath);
                }
                let (id, backpointer_bytes) = read_binding(&git, "gitdir")?;
                let value = std::str::from_utf8(&backpointer_bytes)
                    .map_err(|_| FsafeError::InvalidPath)?
                    .trim_end_matches('\n');
                if value.contains(['\n', '\r', '\0'])
                    || resolve(&paths.git_dir, value)? != granted_root.join(".git")
                {
                    return Err(FsafeError::InvalidPath);
                }
                (Some(bytes), Some((id, backpointer_bytes)))
            }
            _ => return Err(FsafeError::InvalidPath),
        };
        let common_link = if paths.git_dir == paths.common_dir {
            None
        } else {
            let (id, bytes) = read_binding(&git, "commondir")?;
            let value = std::str::from_utf8(&bytes)
                .map_err(|_| FsafeError::InvalidPath)?
                .trim_end_matches('\n');
            if value.contains(['\n', '\r', '\0'])
                || resolve(&paths.git_dir, value)? != paths.common_dir
            {
                return Err(FsafeError::InvalidPath);
            }
            Some((id, bytes))
        };
        let index = git.stat_at("index")?.info;
        if index.kind != FileKind::Regular || index.nlink != 1 {
            return Err(FsafeError::NotRegular);
        }
        let _ = git.read_file_at_identity("index", 64 * 1024 * 1024, index.identity)?;
        Ok(Self {
            paths,
            worktree: root.identity(),
            discovery: discovery.identity,
            discovery_bytes,
            backpointer,
            common_link,
            git_dir: git.identity(),
            common_dir: common.identity(),
            objects: objects.identity(),
            trusted: None,
        })
    }
}

fn read_binding(root: &Root, name: &str) -> Result<(Identity, Vec<u8>), FsafeError> {
    let info = root.stat_at(name)?.info;
    if info.kind != FileKind::Regular || info.nlink != 1 {
        return Err(FsafeError::NotRegular);
    }
    Ok((
        info.identity,
        root.read_file_at_identity(name, 4096, info.identity)?,
    ))
}

fn resolve(base: &Path, value: &str) -> Result<PathBuf, FsafeError> {
    if value.is_empty() {
        return Err(FsafeError::InvalidPath);
    }
    let path = Path::new(value);
    let path = if path.is_absolute() {
        path.to_owned()
    } else {
        base.join(path)
    };
    path.canonicalize().map_err(|source| FsafeError::Io {
        op: "canonicalize",
        path: path.display().to_string(),
        source,
    })
}

fn discover_paths(
    root: &Path,
    trusted: Option<(&crate::RepositoryLayout, &crate::ConfigBinding)>,
    git: &crate::TrustedGitExecutable,
    hooks: &crate::EmptyHooks,
    deadline: noko_clock::InstantUtc,
    run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
) -> Result<RepositoryPaths, FsafeError> {
    if !root.is_absolute() {
        return Err(FsafeError::InvalidPath);
    }
    let hooks = hooks
        .require_current()?
        .to_str()
        .ok_or(FsafeError::InvalidPath)?;
    let mut query = || -> Result<Vec<String>, FsafeError> {
        if let Some((layout, config)) = trusted {
            layout.require_current()?;
            config.require_current()?;
        }
        git.require_current()?;
        let parent = git.path.parent().ok_or(FsafeError::InvalidPath)?;
        let leaf = git
            .path
            .file_name()
            .and_then(|x| x.to_str())
            .ok_or(FsafeError::InvalidPath)?;
        let (fd, identity) = Root::open(parent, true, None)?.open_executable_descriptor(leaf)?;
        if identity != git.identity {
            return Err(FsafeError::IdentityChanged);
        }
        let mut spec = noko_procrun::CommandSpec::new("/dev/fd/3");
        spec.extra_files.push(fd);
        spec.dir = Some(root.to_owned());
        spec.inherit_env = false;
        spec.env = vec![
            ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
            ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
            ("GIT_TERMINAL_PROMPT".into(), "0".into()),
        ];
        spec.args = vec![
            "--no-replace-objects".into(),
            "-c".into(),
            format!("core.hooksPath={hooks}"),
            "-c".into(),
            "core.fsmonitor=false".into(),
            "rev-parse".into(),
            "--path-format=absolute".into(),
        ];
        if let Some((layout, _)) = trusted {
            let text = |path: &Path| {
                path.to_str()
                    .map(str::to_owned)
                    .ok_or(FsafeError::InvalidPath)
            };
            let git_dir = text(layout.git_dir())?;
            let work_tree = text(layout.top_level())?;
            let ceiling = text(layout.top_level().parent().ok_or(FsafeError::InvalidPath)?)?;
            spec.env.extend([
                ("GIT_CEILING_DIRECTORIES".into(), ceiling),
                ("GIT_ATTR_NOSYSTEM".into(), "1".into()),
                ("GIT_NO_REPLACE_OBJECTS".into(), "1".into()),
            ]);
            let mut args = vec!["--git-dir".into(), git_dir, "--work-tree".into(), work_tree];
            for setting in [
                "gc.auto=0",
                "maintenance.auto=false",
                "core.splitIndex=false",
                "core.untrackedCache=false",
                "index.sparse=false",
                "core.sparseCheckout=false",
                "core.attributesFile=/dev/null",
                "core.sharedRepository=umask",
                "protocol.allow=never",
                "core.askPass=",
                "core.editor=false",
                "commit.gpgSign=false",
                "tag.gpgSign=false",
                "credential.interactive=never",
                "http.proxy=",
                "http.extraHeader=",
                "http.cookieFile=",
                "core.pager=cat",
            ] {
                args.extend(["-c".into(), setting.into()]);
            }
            spec.args.splice(1..1, args);
        }
        spec.args.extend(
            [
                "--show-toplevel",
                "--absolute-git-dir",
                "--git-common-dir",
                "--git-path",
                "objects",
                "--git-path",
                "index",
                "--show-object-format",
            ]
            .into_iter()
            .map(str::to_owned),
        );
        spec.deadline = Some(deadline);
        spec.stdout_limit = Some(24576);
        spec.stderr_limit = Some(4096);
        spec.output_limit = Some(28672);
        let result = run(spec);
        if let Some((layout, config)) = trusted {
            layout
                .require_current()
                .map_err(|_| FsafeError::IdentityChanged)?;
            config
                .require_current()
                .map_err(|_| FsafeError::IdentityChanged)?;
        }
        git.require_current()
            .map_err(|_| FsafeError::IdentityChanged)?;
        let result = result?;
        if result.exit_code != 0
            || result.signaled
            || result.truncated
            || result.survivors != 0
            || result.stdout.len() > 24576
            || result.stderr.len() > 4096
        {
            return Err(FsafeError::InvalidPath);
        }
        let text = std::str::from_utf8(&result.stdout).map_err(|_| FsafeError::InvalidPath)?;
        let value = text.strip_suffix('\n').ok_or(FsafeError::InvalidPath)?;
        let lines: Vec<String> = value.split('\n').map(str::to_owned).collect();
        if lines.len() != 6
            || lines
                .iter()
                .any(|line| line.is_empty() || line.len() > 4095 || line.contains(['\r', '\0']))
        {
            return Err(FsafeError::InvalidPath);
        }
        Ok(lines)
    };
    // A single rev-parse emits all six values in order; discovery still runs twice.
    let values = query()?;
    let paths = RepositoryPaths {
        top_level: values[0].clone().into(),
        git_dir: values[1].clone().into(),
        common_dir: values[2].clone().into(),
        objects: values[3].clone().into(),
        index: values[4].clone().into(),
        object_format: values[5].clone(),
    };
    if let Some((layout, _)) = trusted
        && (paths.top_level != layout.top_level()
            || paths.git_dir != layout.git_dir()
            || paths.common_dir != layout.common_dir()
            || paths.objects != layout.common_dir().join("objects")
            || paths.index != layout.git_dir().join("index"))
    {
        return Err(FsafeError::IdentityChanged);
    }
    Ok(paths)
}
