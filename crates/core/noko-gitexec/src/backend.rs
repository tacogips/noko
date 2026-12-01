//! Git-managed ref and index publication under the host's repository custody contract.
use crate::ref_cas::{hex, observe_reflog, valid_branch};
use crate::{
    CommitBackend, CommitBinding, CommitError, CommitInput, CommitJournal, FinalizationStore,
    GitInvocation, IndexState, Observed, PreparePolicy, attempt_ref_cas, prepare_commit,
};
use noko_fsafe::{FsafeError, Root};
use noko_procrun::{CommandSpec, RunResult};
use std::collections::HashSet;

/// Production adapter. The host must bind one store to each common directory and exclude
/// non-owner writers. Owner Git processes must respect Git locks and not create symbolic branches.
pub struct GitCommitBackend<'a, 'g, F> {
    pub invocation: GitInvocation<'g>,
    pub store: &'a FinalizationStore,
    pub policy: PreparePolicy<'a>,
    pub run: &'a mut F,
}

impl<F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>> GitCommitBackend<'_, '_, F> {
    fn git(&mut self, args: Vec<String>) -> Result<RunResult, CommitError> {
        let store = self.store;
        let repository = self.invocation.repository;
        let run = &mut *self.run;
        let mut guarded = |spec| guarded_run(store, self.invocation.store, repository, run, spec);
        let spec = self
            .invocation
            .command(
                &crate::GitPlumbing::try_from(args.as_slice())
                    .map_err(|_| CommitError::Ambiguous)?,
                self.policy.environment,
                &mut guarded,
            )
            .map_err(|_| CommitError::Ambiguous)?;
        let out = guarded(spec).map_err(|_| CommitError::Ambiguous)?;
        if out.signaled
            || out.truncated
            || out.survivors != 0
            || out.stdout.len() > 1024 * 1024
            || out.stderr.len() > 1024 * 1024
        {
            return Err(CommitError::Ambiguous);
        }
        Ok(out)
    }
    fn line(&mut self, args: Vec<String>) -> Result<String, CommitError> {
        let out = self.git(args)?;
        if out.exit_code != 0 {
            return Err(CommitError::Ambiguous);
        }
        let text = std::str::from_utf8(&out.stdout).map_err(|_| CommitError::Ambiguous)?;
        let line = text.strip_suffix('\n').ok_or(CommitError::Ambiguous)?;
        if line.is_empty() || line.contains(['\n', '\r', '\0']) {
            return Err(CommitError::Ambiguous);
        }
        Ok(line.to_owned())
    }
    fn direct(&mut self, branch: &str) -> Result<(), CommitError> {
        let out = self.git(vec!["symbolic-ref".into(), "--quiet".into(), branch.into()])?;
        if out.exit_code != 1 || !out.stdout.is_empty() {
            return Err(CommitError::Ambiguous);
        }
        Ok(())
    }
    fn locks(&self, journal: &CommitJournal) -> Result<(), CommitError> {
        if !valid_branch(&journal.branch) {
            return Err(CommitError::Binding);
        }
        for (root, path) in [
            (
                &self.invocation.repository.paths.git_dir,
                "index.lock".to_owned(),
            ),
            (
                &self.invocation.repository.paths.common_dir,
                format!("{}.lock", journal.branch),
            ),
        ] {
            let root = Root::open(root, true, None).map_err(|_| CommitError::Ambiguous)?;
            match root.stat_at(&path) {
                Err(FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound => {}
                _ => return Err(CommitError::Ambiguous),
            }
        }
        Ok(())
    }
    fn paths(&mut self, tree: &str, files: &[String]) -> Result<HashSet<String>, CommitError> {
        let mut args = vec![
            "diff-index".into(),
            "--cached".into(),
            "--no-renames".into(),
            "--name-only".into(),
            "-z".into(),
            tree.into(),
            "--".into(),
        ];
        args.extend_from_slice(files);
        let out = self.git(args)?;
        if out.exit_code != 0 {
            return Err(CommitError::Ambiguous);
        }
        if out.stdout.is_empty() {
            return Ok(HashSet::new());
        }
        let text = std::str::from_utf8(
            out.stdout
                .strip_suffix(&[0])
                .ok_or(CommitError::Ambiguous)?,
        )
        .map_err(|_| CommitError::Ambiguous)?;
        let mut paths = HashSet::new();
        for path in text.split('\0') {
            if !files.iter().any(|x| x == path) || !paths.insert(path.to_owned()) {
                return Err(CommitError::Ambiguous);
            }
        }
        Ok(paths)
    }
    fn supported_index(&mut self) -> Result<(), CommitError> {
        let sparse = self.line(vec![
            "config".into(),
            "--type=bool".into(),
            "--default=false".into(),
            "--get".into(),
            "core.sparseCheckout".into(),
        ])?;
        if sparse != "false" {
            return Err(CommitError::Ambiguous);
        }
        let split = self.git(vec!["rev-parse".into(), "--shared-index-path".into()])?;
        if split.exit_code != 0 || !matches!(split.stdout.as_slice(), b"" | b"\n") {
            return Err(CommitError::Ambiguous);
        }
        Ok(())
    }
    fn compatibility(&mut self, journal: &CommitJournal) -> Result<IndexState, CommitError> {
        self.supported_index()?;
        let mut args = vec!["ls-files".into(), "-v".into(), "-z".into(), "--".into()];
        args.extend_from_slice(&journal.input.files);
        let listing = self.git(args)?;
        if listing.exit_code != 0 {
            return Err(CommitError::Ambiguous);
        }
        if !listing.stdout.is_empty() {
            let data = listing
                .stdout
                .strip_suffix(&[0])
                .ok_or(CommitError::Ambiguous)?;
            for row in data.split(|b| *b == 0) {
                if row.len() < 3 || row[1] != b' ' || matches!(row[0], b'S' | b's') {
                    return Err(CommitError::Ambiguous);
                }
                let path = std::str::from_utf8(&row[2..]).map_err(|_| CommitError::Ambiguous)?;
                if !journal.input.files.iter().any(|p| p == path) {
                    return Err(CommitError::Ambiguous);
                }
            }
        }
        let candidate = self.paths(&journal.candidate, &journal.input.files)?;
        if candidate.is_empty() {
            return Ok(IndexState::AtCandidate);
        }
        let parent = self.paths(&journal.parent, &journal.input.files)?;
        if !candidate.is_disjoint(&parent) {
            Ok(IndexState::Conflict)
        } else {
            Ok(IndexState::Compatible)
        }
    }
}

impl<F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>> CommitBackend
    for GitCommitBackend<'_, '_, F>
{
    fn check_store(&self, store: &FinalizationStore) -> Result<(), CommitError> {
        if !std::ptr::eq(self.store, store) || !std::ptr::eq(self.store, self.invocation.store) {
            return Err(CommitError::Binding);
        }
        store
            .require_repository(self.invocation.repository)
            .map_err(|_| CommitError::Binding)?;
        let common = self
            .invocation
            .repository
            .paths
            .common_dir
            .to_str()
            .ok_or(CommitError::Binding)?;
        if store
            .path()
            .starts_with(&self.invocation.repository.paths.common_dir)
            || self
                .invocation
                .repository
                .paths
                .common_dir
                .starts_with(store.path())
        {
            return Err(CommitError::Binding);
        }
        store
            .create(
                "repository",
                crate::commit::digest(common.as_bytes()).as_bytes(),
            )
            .map_err(|_| CommitError::Binding)
    }
    fn prepare(
        &mut self,
        binding: &CommitBinding,
        input: &CommitInput,
        token: &str,
    ) -> Result<(CommitJournal, Vec<u8>), CommitError> {
        self.supported_index()?;
        let store = self.store;
        let repository = self.invocation.repository;
        let run = &mut *self.run;
        let mut guarded = |spec| guarded_run(store, self.invocation.store, repository, run, spec);
        prepare_commit(
            &self.invocation,
            self.store,
            binding,
            input,
            token,
            &self.policy,
            &mut guarded,
        )
    }
    fn verify(&mut self, journal: &CommitJournal, _index: &[u8]) -> Result<(), CommitError> {
        if self.line(vec![
            "cat-file".into(),
            "-t".into(),
            journal.candidate.clone(),
        ])? != "commit"
            || self.line(vec![
                "rev-parse".into(),
                "--verify".into(),
                format!("{}^{{tree}}", journal.candidate),
            ])? != journal.tree
            || self.line(vec!["rev-parse".into(), format!("{}^@", journal.candidate)])?
                != journal.parent
        {
            return Err(CommitError::Ambiguous);
        }
        Ok(())
    }
    fn observe(&mut self, journal: &CommitJournal) -> Result<Observed, CommitError> {
        self.locks(journal)?;
        self.direct(&journal.branch)?;
        let head_branch =
            self.line(vec!["symbolic-ref".into(), "--quiet".into(), "HEAD".into()])?;
        let head = self.line(vec![
            "rev-parse".into(),
            "--verify".into(),
            journal.branch.clone(),
        ])?;
        if !hex(&head, journal.parent.len()) {
            return Err(CommitError::Ambiguous);
        }
        if self.line(vec![
            "rev-parse".into(),
            "--verify".into(),
            format!("{}^{{commit}}", journal.branch),
        ])? != head
        {
            return Err(CommitError::Ambiguous);
        }
        let store = self.store;
        let repository = self.invocation.repository;
        let run = &mut *self.run;
        let mut guarded = |spec| guarded_run(store, self.invocation.store, repository, run, spec);
        let seen = observe_reflog(
            &self.invocation,
            journal,
            self.policy.environment,
            &mut guarded,
        )?;
        if seen {
            self.verify(journal, &[])?;
        }
        let index = self.compatibility(journal)?;
        self.direct(&journal.branch)?;
        let end_branch = self.line(vec!["symbolic-ref".into(), "--quiet".into(), "HEAD".into()])?;
        if head_branch != end_branch {
            return Err(CommitError::Ambiguous);
        }
        Ok(Observed {
            head,
            branch: journal.branch.clone(),
            head_branch,
            seen,
            index,
        })
    }
    fn advance(&mut self, journal: &CommitJournal) -> Result<(), CommitError> {
        self.locks(journal)?;
        let store = self.store;
        let repository = self.invocation.repository;
        let run = &mut *self.run;
        let mut guarded = |spec| guarded_run(store, self.invocation.store, repository, run, spec);
        attempt_ref_cas(
            &self.invocation,
            journal,
            self.policy.environment,
            &mut guarded,
        )
    }
    fn sync_index(&mut self, journal: &CommitJournal) -> Result<(), CommitError> {
        self.locks(journal)?;
        let out = self.git(vec![
            "read-tree".into(),
            "-m".into(),
            "-i".into(),
            journal.parent.clone(),
            journal.candidate.clone(),
        ])?;
        if out.exit_code != 0 {
            return Err(CommitError::Ambiguous);
        }
        if !self
            .paths(&journal.candidate, &journal.input.files)?
            .is_empty()
            || self.line(vec!["symbolic-ref".into(), "--quiet".into(), "HEAD".into()])?
                != journal.branch
        {
            return Err(CommitError::Ambiguous);
        }
        let state = self.observe(journal)?;
        if !state.seen
            || state.head != journal.candidate
            || state.head_branch != journal.branch
            || state.index != IndexState::AtCandidate
        {
            return Err(CommitError::Ambiguous);
        }
        Ok(())
    }
}

fn guarded_run<F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>>(
    store: &FinalizationStore,
    invocation_store: &FinalizationStore,
    repository: &crate::RepositoryIdentity,
    run: &mut F,
    spec: CommandSpec,
) -> Result<RunResult, FsafeError> {
    if !std::ptr::eq(store, invocation_store) {
        return Err(FsafeError::IdentityChanged);
    }
    store
        .require_repository(repository)
        .map_err(|_| FsafeError::IdentityChanged)?;
    let result = run(spec);
    store
        .require_repository(repository)
        .map_err(|_| FsafeError::IdentityChanged)?;
    result
}

/// Backend for a host grant. Its identity is bound into the capability digest,
/// so a changed identity cannot prepare or replay an existing journal.
pub struct HostGitCommitBackend<'a, 'g, F> {
    pub backend: GitCommitBackend<'a, 'g, F>,
    pub identity: &'a crate::HostCommitIdentity,
    /// Digest of the effective capability excluding the identity.
    pub base_capability_digest: &'a str,
}

impl<F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>> CommitBackend
    for HostGitCommitBackend<'_, '_, F>
{
    fn check_binding(&self, binding: &CommitBinding) -> Result<(), CommitError> {
        if binding.capability_digest
            != self
                .identity
                .bind_capability_digest(self.base_capability_digest)?
        {
            return Err(CommitError::Binding);
        }
        Ok(())
    }
    fn check_store(&self, store: &FinalizationStore) -> Result<(), CommitError> {
        self.backend.check_store(store)
    }
    fn prepare(
        &mut self,
        binding: &CommitBinding,
        input: &CommitInput,
        token: &str,
    ) -> Result<(CommitJournal, Vec<u8>), CommitError> {
        self.check_binding(binding)?;
        self.backend.supported_index()?;
        let b = &mut self.backend;
        let mut guarded = |spec| {
            guarded_run(
                b.store,
                b.invocation.store,
                b.invocation.repository,
                b.run,
                spec,
            )
        };
        crate::prepare_commit_with_identity(
            &b.invocation,
            b.store,
            binding,
            input,
            token,
            &b.policy,
            self.identity,
            &mut guarded,
        )
    }
    fn verify(&mut self, journal: &CommitJournal, index: &[u8]) -> Result<(), CommitError> {
        self.backend.verify(journal, index)
    }
    fn observe(&mut self, journal: &CommitJournal) -> Result<Observed, CommitError> {
        self.backend.observe(journal)
    }
    fn advance(&mut self, journal: &CommitJournal) -> Result<(), CommitError> {
        self.backend.advance(journal)
    }
    fn sync_index(&mut self, journal: &CommitJournal) -> Result<(), CommitError> {
        self.backend.sync_index(journal)
    }
}
