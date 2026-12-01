//! Confined, host-owned process adapter for the durable transport transaction.
use crate::{
    ApprovedDestination, FinalizationStore, Isolation, RepositoryIdentity, TransportError,
    TransportPort, TrustedGitExecutable,
};
use noko_clock::{Clock, SystemClock};
use noko_fsafe::{Container, Root};
use noko_procrun::{CommandSpec, RunResult};
use std::{path::Path, time::Duration};

/// Bind the admitted repository, exact destination and pinned executables to an
/// independently authenticated capability. Recompute before remote observation.
pub fn transport_capability_digest(
    base: &str,
    source: &RepositoryIdentity,
    git: &TrustedGitExecutable,
    helper: &TrustedGitExecutable,
    destination: &ApprovedDestination,
    policy: &crate::TransportPolicy,
    bounds: (u64, usize),
) -> Result<String, TransportError> {
    if base.is_empty() || !crate::transport::valid_destination(destination) {
        return Err(TransportError::Admission);
    }
    source
        .require_current()
        .map_err(|_| TransportError::Admission)?;
    git.require_current()
        .map_err(|_| TransportError::Admission)?;
    helper
        .require_current()
        .map_err(|_| TransportError::Admission)?;
    let paths = &source.paths;
    let identities = [
        &paths.top_level,
        &paths.git_dir,
        &paths.common_dir,
        &paths.objects,
    ]
    .map(|p| Root::open(p, true, None).map(|r| r.identity()));
    let [a, b, c, d] = identities;
    let ids = [a, b, c, d].map(|x| x.map(|i| (i.dev, i.ino)));
    let [a, b, c, d] = ids;
    let bytes = serde_json::to_vec(&(
        "noko-transport-host-v1",
        base,
        (
            &paths.top_level,
            &paths.git_dir,
            &paths.common_dir,
            &paths.objects,
            &paths.object_format,
        ),
        (
            a.map_err(|_| TransportError::Admission)?,
            b.map_err(|_| TransportError::Admission)?,
            c.map_err(|_| TransportError::Admission)?,
            d.map_err(|_| TransportError::Admission)?,
        ),
        (&git.path, git.identity.dev, git.identity.ino),
        (&helper.path, helper.identity.dev, helper.identity.ino),
        (&destination.remote, &destination.branch, &destination.url),
        policy,
        bounds,
    ))
    .map_err(|_| TransportError::Admission)?;
    Ok(crate::commit::digest(&bytes))
}

/// The host must return only after the complete process tree is known to have stopped.
/// An error means shutdown is unverified, and scratch is retained for host recovery.
pub trait TransportProcess {
    fn run(&mut self, command: CommandSpec) -> Result<RunResult, TransportError>;
}

impl<F> TransportProcess for F
where
    F: FnMut(CommandSpec) -> Result<RunResult, ()>,
{
    fn run(&mut self, command: CommandSpec) -> Result<RunResult, TransportError> {
        self(command).map_err(|()| TransportError::Process)
    }
}

/// A private repository and an exact, host-approved HTTPS destination.
/// The host retains exclusive control of the finalization store and source repository
/// throughout this adapter's lifetime, including all subprocesses.
pub struct ProcessTransport<'a, P> {
    git: &'a TrustedGitExecutable,
    helper: &'a TrustedGitExecutable,
    source: &'a RepositoryIdentity,
    process: P,
    container: Option<Container>,
    isolation: Isolation,
    destination: ApprovedDestination,
    deadline: noko_clock::InstantUtc,
    uncertain: bool,
}

impl<'a, P: TransportProcess> ProcessTransport<'a, P> {
    /// Create an owned scratch repository inside the private finalization store.
    /// HTTPS is supported; other transports must be admitted by a separate adapter.
    pub fn new(
        store: &FinalizationStore,
        source: &'a RepositoryIdentity,
        git: &'a TrustedGitExecutable,
        helper: &'a TrustedGitExecutable,
        destination: ApprovedDestination,
        bounds: (u64, usize),
        process: P,
    ) -> Result<Self, TransportError> {
        let (deadline_millis, output_limit) = bounds;
        if !crate::transport::valid_destination(&destination)
            || !destination.url.starts_with("https://")
            || deadline_millis == 0
            || deadline_millis > 300_000
            || output_limit == 0
            || output_limit > 1024 * 1024
        {
            return Err(TransportError::Admission);
        }
        source
            .require_current()
            .map_err(|_| TransportError::Admission)?;
        git.require_current()
            .map_err(|_| TransportError::Admission)?;
        helper
            .require_current()
            .map_err(|_| TransportError::Admission)?;
        if !std::fs::symlink_metadata(source.paths.objects.join("info/alternates"))
            .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            return Err(TransportError::Admission);
        }
        let objects = source
            .paths
            .objects
            .to_str()
            .filter(|s| !s.contains(['\n', '\r']))
            .ok_or(TransportError::Admission)?;
        let container = Container::create(&store.path().join("transport"), "git-")
            .map_err(|_| TransportError::Process)?;
        let root = container.path();
        let setup = || -> std::io::Result<()> {
            for dir in [
                "repo",
                "repo/objects",
                "repo/objects/info",
                "repo/objects/pack",
                "repo/refs",
                "repo/refs/heads",
                "home",
                "hooks",
            ] {
                std::fs::create_dir(root.join(dir))?;
            }
            let config = if source.paths.object_format == "sha256" {
                "[core]\n\trepositoryformatversion = 1\n\tbare = true\n[extensions]\n\tobjectformat = sha256\n"
            } else {
                "[core]\n\trepositoryformatversion = 0\n\tbare = true\n"
            };
            std::fs::write(root.join("repo/config"), config)?;
            std::fs::write(root.join("repo/HEAD"), "ref: refs/heads/noko-source\n")?;
            std::fs::write(
                root.join("repo/objects/info/alternates"),
                format!("{objects}\n"),
            )?;
            Ok(())
        };
        if setup().is_err() {
            let _ = container.destroy();
            return Err(TransportError::Process);
        }
        let isolation = Isolation {
            bare_repository: root.join("repo"),
            empty_home: root.join("home"),
            source_objects: source.paths.objects.clone(),
            deadline_millis,
            output_limit,
        };
        let deadline = SystemClock.now() + Duration::from_millis(deadline_millis);
        Ok(Self {
            git,
            helper,
            source,
            process,
            container: Some(container),
            isolation,
            destination,
            deadline,
            uncertain: false,
        })
    }
    /// Isolation bound to this owner, for the transport transaction.
    pub fn isolation(&self) -> &Isolation {
        &self.isolation
    }
    /// Delete only this owner's scratch after verified process shutdown.
    pub fn cleanup(mut self) -> Result<P, TransportError> {
        if self.uncertain {
            return Err(TransportError::Process);
        }
        self.container
            .take()
            .ok_or(TransportError::Process)?
            .destroy()
            .map_err(|_| TransportError::Process)?;
        Ok(self.process)
    }
    fn matches(&self, isolation: &Isolation, destination: &ApprovedDestination) -> bool {
        *isolation == self.isolation
            && *destination == self.destination
            && self
                .container
                .as_ref()
                .is_some_and(|c| c.require_identity().is_ok())
            && self.source.require_current().is_ok()
            && std::fs::symlink_metadata(self.source.paths.objects.join("info/alternates"))
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
    }
    fn run(&mut self, arguments: &[String]) -> Result<RunResult, TransportError> {
        self.git
            .require_current()
            .map_err(|_| TransportError::Admission)?;
        self.helper
            .require_current()
            .map_err(|_| TransportError::Admission)?;
        let descriptor = |exe: &TrustedGitExecutable| {
            let parent = exe.path.parent().ok_or(TransportError::Admission)?;
            let leaf = exe
                .path
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or(TransportError::Admission)?;
            let (fd, identity) = Root::open(parent, true, None)
                .and_then(|r| r.open_executable_descriptor(leaf))
                .map_err(|_| TransportError::Admission)?;
            if identity != exe.identity {
                return Err(TransportError::Admission);
            }
            Ok(fd)
        };
        let mut spec = CommandSpec::new("/dev/fd/3");
        spec.extra_files.push(descriptor(self.git)?);
        spec.extra_files.push(descriptor(self.helper)?);
        spec.inherit_env = false;
        spec.env = vec![
            (
                "HOME".into(),
                self.isolation.empty_home.to_string_lossy().into_owned(),
            ),
            ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
            ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
            ("GIT_TERMINAL_PROMPT".into(), "0".into()),
            ("GIT_PAGER".into(), "cat".into()),
            ("GIT_OPTIONAL_LOCKS".into(), "0".into()),
        ];
        let hooks = self
            .container
            .as_ref()
            .ok_or(TransportError::Admission)?
            .path()
            .join("hooks");
        let path = |p: &Path| {
            p.to_str()
                .map(str::to_owned)
                .ok_or(TransportError::Admission)
        };
        spec.args = vec![
            "--no-replace-objects".into(),
            "--git-dir".into(),
            path(&self.isolation.bare_repository)?,
        ];
        for config in [
            format!("core.hooksPath={}", path(&hooks)?),
            "core.fsmonitor=false".into(),
            "credential.helper=".into(),
            "credential.helper=/dev/fd/4".into(),
            "credential.interactive=never".into(),
            "http.proxy=".into(),
            "http.extraHeader=".into(),
            "http.cookieFile=".into(),
            "http.followRedirects=false".into(),
            "protocol.allow=never".into(),
            "protocol.https.allow=always".into(),
        ] {
            spec.args.extend(["-c".into(), config]);
        }
        spec.args.extend_from_slice(arguments);
        spec.dir = Some(self.isolation.bare_repository.clone());
        spec.deadline = Some(self.deadline);
        let limit = self.isolation.output_limit as u64;
        spec.stdout_limit = Some(limit);
        spec.stderr_limit = Some(limit);
        spec.output_limit = Some(limit);
        let result = self.process.run(spec).map_err(|_| {
            self.uncertain = true;
            TransportError::Process
        })?;
        if result.survivors != 0 {
            self.uncertain = true;
        }
        if result.signaled
            || result.truncated
            || result.survivors != 0
            || result.stdout_invalid_utf8
        {
            return Err(TransportError::Process);
        }
        Ok(result)
    }
    fn success(&mut self, args: &[String]) -> Result<RunResult, TransportError> {
        let result = self.run(args)?;
        if result.exit_code != 0 {
            return Err(TransportError::Process);
        }
        Ok(result)
    }
    fn commit(&mut self, hash: &str) -> Result<(), TransportError> {
        if !crate::transport::hash(hash)
            || hash.len()
                != if self.source.paths.object_format == "sha256" {
                    64
                } else {
                    40
                }
        {
            return Err(TransportError::Admission);
        }
        self.success(&["cat-file".into(), "-e".into(), format!("{hash}^{{commit}}")])?;
        Ok(())
    }
}
impl<P: TransportProcess> TransportPort for ProcessTransport<'_, P> {
    fn approve(&mut self, destination: &ApprovedDestination) -> bool {
        *destination == self.destination
    }
    fn remote_tip(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
    ) -> Result<Option<String>, TransportError> {
        if !self.matches(isolation, destination) {
            return Err(TransportError::Admission);
        }
        let out = self.success(&[
            "ls-remote".into(),
            "--refs".into(),
            "--".into(),
            destination.url.clone(),
            destination.branch.clone(),
        ])?;
        let text = std::str::from_utf8(&out.stdout).map_err(|_| TransportError::Process)?;
        if text.is_empty() {
            return Ok(None);
        }
        let line = text.strip_suffix('\n').ok_or(TransportError::Process)?;
        let (hash, reference) = line.split_once('\t').ok_or(TransportError::Process)?;
        if reference != destination.branch
            || !crate::transport::hash(hash)
            || hash.len()
                != if self.source.paths.object_format == "sha256" {
                    64
                } else {
                    40
                }
        {
            return Err(TransportError::Process);
        }
        Ok(Some(hash.to_owned()))
    }
    fn is_ancestor(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
        tip: &str,
        head: &str,
    ) -> Result<bool, TransportError> {
        if !self.matches(isolation, destination) || !crate::transport::hash(tip) {
            return Err(TransportError::Admission);
        }
        self.commit(head)?;
        self.success(&[
            "fetch".into(),
            "--no-tags".into(),
            "--no-write-fetch-head".into(),
            "--no-recurse-submodules".into(),
            "--".into(),
            destination.url.clone(),
            tip.into(),
        ])?;
        self.commit(tip)?;
        let result = self.run(&[
            "merge-base".into(),
            "--is-ancestor".into(),
            tip.into(),
            head.into(),
        ])?;
        match result.exit_code {
            0 => Ok(true),
            1 => Ok(false),
            _ => Err(TransportError::Process),
        }
    }
    fn push(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
        head: &str,
        expected_old: Option<&str>,
    ) -> Result<(), TransportError> {
        if !self.matches(isolation, destination)
            || expected_old.is_some_and(|h| !crate::transport::hash(h) || h.len() != head.len())
        {
            return Err(TransportError::Admission);
        }
        self.commit(head)?;
        if let Some(old) = expected_old
            && !self.is_ancestor(isolation, destination, old, head)?
        {
            return Err(TransportError::Diverged);
        }
        self.success(&[
            "update-ref".into(),
            "refs/heads/noko-source".into(),
            head.into(),
        ])?;
        let lease = format!(
            "--force-with-lease={}:{}",
            destination.branch,
            expected_old.unwrap_or("")
        );
        self.success(&[
            "push".into(),
            "--porcelain".into(),
            lease,
            "--".into(),
            destination.url.clone(),
            format!("refs/heads/noko-source:{}", destination.branch),
        ])?;
        if self.remote_tip(isolation, destination)?.as_deref() != Some(head) {
            return Err(TransportError::PossibleEffect);
        }
        Ok(())
    }
}
