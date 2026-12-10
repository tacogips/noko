use noko_clock::InstantUtc;
use noko_fsafe::{FileKind, FsafeError, Root, current_euid};
use noko_procrun::CommandSpec;
use std::path::{Component, Path, PathBuf};

/// An absolute executable whose file and ancestors meet the host trust policy.
#[derive(Debug, Clone)]
pub struct TrustedGitExecutable {
    pub(crate) path: PathBuf,
    pub(crate) identity: noko_fsafe::Identity,
}

impl TrustedGitExecutable {
    /// Admit an executable without following links in its path.
    pub fn admit(path: &Path) -> Result<Self, FsafeError> {
        if !path.is_absolute()
            || path
                .components()
                .any(|c| !matches!(c, Component::RootDir | Component::Normal(_)))
        {
            return Err(FsafeError::InvalidPath);
        }
        let owner = current_euid();
        for ancestor in path.ancestors().skip(1) {
            let root = Root::open(ancestor, true, None)?;
            let info = root.stat_at("")?.info;
            if (info.uid != 0 && info.uid != owner) || info.mode & 0o022 != 0 {
                return Err(FsafeError::PermissiveMode);
            }
        }
        let parent = path.parent().ok_or(FsafeError::InvalidPath)?;
        let leaf = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(FsafeError::InvalidPath)?;
        let root = Root::open(parent, true, None)?;
        let info = root.stat_at(leaf)?.info;
        if info.kind != FileKind::Regular
            || (info.uid != 0 && info.uid != owner)
            || info.mode & 0o6022 != 0
            || info.mode & 0o111 == 0
        {
            return Err(FsafeError::PermissiveMode);
        }
        let (_, identity) = root.open_executable_descriptor(leaf)?;
        if identity != info.identity {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(Self {
            path: path.to_owned(),
            identity,
        })
    }

    /// Recheck the admission immediately before use.
    pub fn require_current(&self) -> Result<(), FsafeError> {
        let current = Self::admit(&self.path)?;
        if current.identity != self.identity {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
}

/// Constructs a confined Git command for a previously admitted repository.
pub struct GitInvocation<'a> {
    pub git: &'a TrustedGitExecutable,
    pub repository: &'a crate::RepositoryIdentity,
    pub empty_hooks: &'a crate::EmptyHooks,
    pub store: &'a crate::FinalizationStore,
    pub deadline: InstantUtc,
}

impl GitInvocation<'_> {
    /// Build argv-only execution with a clean environment and a one MiB output cap.
    /// `environment` is the host-provided allowlist, not authored input.
    pub fn command(
        &self,
        arguments: &crate::GitPlumbing,
        environment: &[(String, String)],
        run: &mut impl FnMut(CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<CommandSpec, FsafeError> {
        self.store
            .require_repository(self.repository)
            .map_err(|_| FsafeError::IdentityChanged)?;
        let graft = self
            .store
            .graft_path()
            .map_err(|_| FsafeError::IdentityChanged)?;
        self.git.require_current()?;
        self.repository
            .revalidate(self.git, self.empty_hooks, self.deadline, run)?;
        self.store
            .require_repository(self.repository)
            .map_err(|_| FsafeError::IdentityChanged)?;
        let git_dir = absolute_text(&self.repository.paths.git_dir)?;
        let work_tree = absolute_text(&self.repository.paths.top_level)?;
        let hooks = absolute_text(self.empty_hooks.require_current()?)?;
        let parent = self.git.path.parent().ok_or(FsafeError::InvalidPath)?;
        let leaf = self
            .git
            .path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(FsafeError::InvalidPath)?;
        let (descriptor, identity) =
            Root::open(parent, true, None)?.open_executable_descriptor(leaf)?;
        if identity != self.git.identity {
            return Err(FsafeError::IdentityChanged);
        }
        let mut spec = CommandSpec::new("/dev/fd/3");
        spec.extra_files.push(descriptor);
        spec.inherit_env = false;
        spec.env = environment
            .iter()
            .filter(|(key, _)| {
                matches!(key.as_str(), "TMPDIR" | "LANG" | "TZ") || key.starts_with("LC_")
            })
            .cloned()
            .collect();
        spec.env.extend([
            ("GIT_TERMINAL_PROMPT".into(), "0".into()),
            ("GIT_PAGER".into(), "cat".into()),
            ("GIT_LITERAL_PATHSPECS".into(), "1".into()),
            ("GIT_OPTIONAL_LOCKS".into(), "0".into()),
            ("GIT_GRAFT_FILE".into(), absolute_text(&graft)?.into()),
        ]);
        // Commit custody must not consult the invoking user's Git configuration.
        // Discovery already uses the same isolation; keep every subsequent
        // command under it as well.
        {
            spec.env.extend([
                ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
                ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
                ("GIT_ATTR_NOSYSTEM".into(), "1".into()),
                ("GIT_NO_REPLACE_OBJECTS".into(), "1".into()),
                (
                    "GIT_CEILING_DIRECTORIES".into(),
                    absolute_text(
                        self.repository
                            .paths
                            .top_level
                            .parent()
                            .ok_or(FsafeError::InvalidPath)?,
                    )?
                    .into(),
                ),
            ]);
        }
        spec.args = vec![
            "--no-replace-objects".into(),
            "--git-dir".into(),
            git_dir.into(),
            "--work-tree".into(),
            work_tree.into(),
        ];
        for setting in [
            format!("core.hooksPath={hooks}"),
            "core.fsmonitor=false".into(),
            "commit.gpgSign=false".into(),
            "tag.gpgSign=false".into(),
            "credential.interactive=never".into(),
            "http.proxy=".into(),
            "http.extraHeader=".into(),
            "http.cookieFile=".into(),
            "core.pager=cat".into(),
        ] {
            spec.args.extend(["-c".into(), setting]);
        }
        {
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
            ] {
                // The read-only probe must observe the actual setting to reject sparse indexes.
                if setting == "core.sparseCheckout=false"
                    && arguments
                        .arguments()
                        .first()
                        .is_some_and(|arg| arg == "config")
                {
                    continue;
                }
                spec.args.extend(["-c".into(), setting.into()]);
            }
        }
        spec.args.extend_from_slice(arguments.arguments());
        spec.stdin = arguments.stdin().map(<[u8]>::to_vec);
        spec.dir = Some(self.repository.paths.top_level.clone());
        spec.deadline = Some(self.deadline);
        spec.stdout_limit = Some(1024 * 1024);
        spec.stderr_limit = Some(1024 * 1024);
        spec.output_limit = Some(1024 * 1024);
        Ok(spec)
    }
}

fn absolute_text(path: &Path) -> Result<&str, FsafeError> {
    path.to_str()
        .filter(|_| path.is_absolute())
        .ok_or(FsafeError::InvalidPath)
}
