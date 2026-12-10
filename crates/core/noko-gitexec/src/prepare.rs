//! Confined preparation of a commit and its private index.
use crate::{
    CommitBinding, CommitError, CommitInput, CommitJournal, FinalizationStore, GitInvocation,
    commit,
};
use noko_fsafe::{Container, FileKind, FsafeError, Root};
use noko_procrun::{CommandSpec, RunResult};
use std::collections::{BTreeMap, BTreeSet};

const MAX_INDEX: u64 = 64 * 1024 * 1024;
const MAX_FILE: u64 = 64 * 1024 * 1024;

fn fail() -> CommitError {
    CommitError::Backend("Git preparation rejected".into())
}
fn fs(_: FsafeError) -> CommitError {
    fail()
}
fn words(args: &[&str]) -> Vec<String> {
    args.iter().map(|s| (*s).to_owned()).collect()
}
fn oid(s: &str, len: usize) -> bool {
    s.len() == len
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn line(bytes: &[u8]) -> Result<&str, CommitError> {
    let s = std::str::from_utf8(bytes)
        .map_err(|_| fail())?
        .strip_suffix('\n')
        .ok_or_else(fail)?;
    if s.is_empty() || s.contains(['\n', '\r', '\0']) {
        return Err(fail());
    }
    Ok(s)
}
fn fields(bytes: &[u8]) -> Result<Vec<&str>, CommitError> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let s = std::str::from_utf8(bytes.strip_suffix(&[0]).ok_or_else(fail)?).map_err(|_| fail())?;
    let parts: Vec<_> = s.split('\0').collect();
    if parts.iter().any(|x| x.is_empty()) {
        return Err(fail());
    }
    Ok(parts)
}

struct Session<'a, 'b, F> {
    invocation: &'a GitInvocation<'b>,
    environment: &'a [(String, String)],
    run: &'a mut F,
    index: Option<String>,
}
impl<F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>> Session<'_, '_, F> {
    fn git(
        &mut self,
        args: Vec<String>,
        stdin: Option<Vec<u8>>,
        extra: &[(String, String)],
    ) -> Result<Vec<u8>, CommitError> {
        let plumbing =
            crate::GitPlumbing::try_from(args.as_slice()).map_err(|_| CommitError::Ambiguous)?;
        self.execute(&plumbing, stdin, extra)
    }
    fn execute(
        &mut self,
        plumbing: &crate::GitPlumbing,
        stdin: Option<Vec<u8>>,
        extra: &[(String, String)],
    ) -> Result<Vec<u8>, CommitError> {
        if plumbing.stdin().is_some() && stdin.is_some() {
            return Err(CommitError::Ambiguous);
        }
        let mut spec = self
            .invocation
            .command(plumbing, self.environment, self.run)
            .map_err(fs)?;
        if let Some(index) = &self.index {
            spec.env.push(("GIT_INDEX_FILE".into(), index.clone()));
        }
        spec.env.extend_from_slice(extra);
        if stdin.is_some() {
            spec.stdin = stdin;
        }
        let output = (self.run)(spec).map_err(fs)?;
        if output.exit_code != 0
            || output.signaled
            || output.truncated
            || output.survivors != 0
            || output.stdout.len() > 1024 * 1024
            || output.stderr.len() > 1024 * 1024
        {
            return Err(fail());
        }
        Ok(output.stdout)
    }
    fn one(&mut self, args: &[&str]) -> Result<String, CommitError> {
        Ok(line(&self.git(words(args), None, &[])?)?.to_owned())
    }
}

/// Host-owned preparation policy. The caller must verify ownership of the exact
/// GitHub noreply address before supplying it; authored workflow input must not
/// control this value. `None` permits only empty resolved email addresses.
pub struct PreparePolicy<'a> {
    pub verified_owner_noreply: Option<&'a str>,
    pub environment: &'a [(String, String)],
}

/// Prepare a journal and private index using a caller-owned, admitted process port.
/// The port must enforce the supplied deadline and prove process termination. This
/// function creates Git objects but does not update refs or the canonical index.
pub fn prepare_commit<F>(
    invocation: &GitInvocation<'_>,
    store: &FinalizationStore,
    binding: &CommitBinding,
    input: &CommitInput,
    token: &str,
    policy: &PreparePolicy<'_>,
    run: &mut F,
) -> Result<(CommitJournal, Vec<u8>), CommitError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    prepare_commit_inner(invocation, store, binding, input, token, policy, None, run)
}

/// Prepare using the exact host identity, without consulting Git's configured identity.
#[allow(clippy::too_many_arguments)]
pub fn prepare_commit_with_identity<F>(
    invocation: &GitInvocation<'_>,
    store: &FinalizationStore,
    binding: &CommitBinding,
    input: &CommitInput,
    token: &str,
    policy: &PreparePolicy<'_>,
    identity: &crate::HostCommitIdentity,
    run: &mut F,
) -> Result<(CommitJournal, Vec<u8>), CommitError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    prepare_commit_inner(
        invocation,
        store,
        binding,
        input,
        token,
        policy,
        Some(identity),
        run,
    )
}

#[allow(clippy::too_many_arguments)]
fn prepare_commit_inner<F>(
    invocation: &GitInvocation<'_>,
    store: &FinalizationStore,
    binding: &CommitBinding,
    input: &CommitInput,
    token: &str,
    policy: &PreparePolicy<'_>,
    identity: Option<&crate::HostCommitIdentity>,
    run: &mut F,
) -> Result<(CommitJournal, Vec<u8>), CommitError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    commit::validate(binding, input, &[])?;
    if !oid(token, 32)
        || policy
            .verified_owner_noreply
            .is_some_and(|s| !valid_noreply(s))
    {
        return Err(CommitError::InvalidInput);
    }
    let repo = invocation.repository;
    let gitdir = Root::open(&repo.paths.git_dir, true, None).map_err(fs)?;
    match gitdir.stat_at("index.lock") {
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => (),
        _ => return Err(fail()),
    }
    repo.require_current().map_err(fs)?;
    let info = gitdir.stat_at("index").map_err(fs)?;
    let original = gitdir
        .read_file_at_identity("index", MAX_INDEX, info.info.identity)
        .map_err(fs)?;
    if gitdir.stat_at("index").map_err(fs)? != info {
        return Err(fail());
    }
    let private = Container::create(&store.path().join("tmp"), "commit-index-").map_err(fs)?;
    let result = prepare_inner(
        invocation,
        (binding, input),
        token,
        policy,
        identity,
        run,
        &private,
        &original,
    );
    let cleanup = private.destroy().map_err(fs);
    match (result, cleanup) {
        (Ok(value), Ok(())) => Ok(value),
        (Err(e), _) | (_, Err(e)) => Err(e),
    }
}

#[allow(clippy::too_many_arguments)]
fn prepare_inner<F>(
    invocation: &GitInvocation<'_>,
    request: (&CommitBinding, &CommitInput),
    token: &str,
    policy: &PreparePolicy<'_>,
    host_identity: Option<&crate::HostCommitIdentity>,
    run: &mut F,
    private: &Container,
    original: &[u8],
) -> Result<(CommitJournal, Vec<u8>), CommitError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    let (binding, input) = request;
    private
        .root()
        .write_atomic("index", original, 0o600)
        .map_err(fs)?;
    let path = private
        .path()
        .join("index")
        .to_str()
        .ok_or_else(fail)?
        .to_owned();
    let mut session = Session {
        invocation,
        environment: policy.environment,
        run,
        index: Some(path),
    };
    let hash_len = if invocation.repository.paths.object_format == "sha1" {
        40
    } else {
        64
    };
    let parent = session.one(&["rev-parse", "--verify", "HEAD^{commit}"])?;
    let parent_tree = session.one(&["rev-parse", "--verify", "HEAD^{tree}"])?;
    let branch = session.one(&["symbolic-ref", "--quiet", "HEAD"])?;
    if !oid(&parent, hash_len)
        || !oid(&parent_tree, hash_len)
        || !branch.starts_with("refs/heads/")
        || branch.len() <= 11
    {
        return Err(fail());
    }
    let allowed: BTreeSet<&str> = input.files.iter().map(String::as_str).collect();
    let existing = session.git(
        words(&[
            "diff",
            "--cached",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--name-only",
            "-z",
            &parent,
            "--",
        ]),
        None,
        &[],
    )?;
    if fields(&existing)?.iter().any(|p| !allowed.contains(p)) {
        return Err(fail());
    }
    let listing = session.git(words(&["ls-files", "--stage", "-z"]), None, &[])?;
    let mut tracked = BTreeMap::new();
    for row in fields(&listing)? {
        let (meta, path) = row.split_once('\t').ok_or_else(fail)?;
        let mut parts = meta.split(' ');
        let mode = parts.next().ok_or_else(fail)?;
        let hash = parts.next().ok_or_else(fail)?;
        let stage = parts.next().ok_or_else(fail)?;
        if parts.next().is_some()
            || stage != "0"
            || !oid(hash, hash_len)
            || tracked.insert(path.to_owned(), mode.to_owned()).is_some()
        {
            return Err(fail());
        }
    }
    let mut pathspec = Vec::new();
    for path in &input.files {
        pathspec.extend_from_slice(path.as_bytes());
        pathspec.push(0);
    }
    let attrs = session.git(
        words(&["check-attr", "-z", "--stdin", "filter"]),
        Some(pathspec),
        &[],
    )?;
    let attrs = fields(&attrs)?;
    if attrs.len() != input.files.len() * 3
        || attrs
            .as_chunks::<3>()
            .0
            .iter()
            .zip(&input.files)
            .any(|(a, path)| {
                a[0] != path || a[1] != "filter" || !matches!(a[2], "unspecified" | "unset")
            })
    {
        return Err(fail());
    }
    let filemode = session.one(&[
        "config",
        "--default=true",
        "--type=bool",
        "--get",
        "core.filemode",
    ])?;
    if !matches!(filemode.as_str(), "true" | "false") {
        return Err(fail());
    }
    let root = Root::open(&invocation.repository.paths.top_level, true, None).map_err(fs)?;
    for path in &input.files {
        let entry = root.stat_at(path);
        match entry {
            Ok(stat) if stat.info.kind == FileKind::Regular && stat.info.nlink == 1 => {
                let content = root
                    .read_file_at_identity(path, MAX_FILE, stat.info.identity)
                    .map_err(fs)?;
                if root.stat_at(path).map_err(fs)? != stat {
                    return Err(fail());
                }
                let hash = line(&session.git(
                    words(&["hash-object", "-w", "--no-filters", "--stdin"]),
                    Some(content),
                    &[],
                )?)?
                .to_owned();
                if !oid(&hash, hash_len) {
                    return Err(fail());
                }
                let mode = if filemode == "false" {
                    tracked
                        .get(path)
                        .filter(|m| matches!(m.as_str(), "100644" | "100755"))
                        .map(String::as_str)
                        .unwrap_or("100644")
                } else if stat.info.mode & 0o111 != 0 {
                    "100755"
                } else {
                    "100644"
                };
                session.execute(
                    &crate::GitPlumbing::stage_index_entry(mode, &hash, hash_len, path)
                        .map_err(fs)?,
                    None,
                    &[],
                )?;
            }
            Err(FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound && tracked.contains_key(path) =>
            {
                session.git(
                    vec![
                        "update-index".into(),
                        "--force-remove".into(),
                        "--".into(),
                        path.clone(),
                    ],
                    None,
                    &[],
                )?;
            }
            _ => return Err(fail()),
        }
    }
    let diff = session.git(
        words(&[
            "diff",
            "--cached",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--name-only",
            "-z",
            &parent,
            "--",
        ]),
        None,
        &[],
    )?;
    let changed: BTreeSet<_> = fields(&diff)?.into_iter().collect();
    if changed != allowed {
        return Err(fail());
    }
    let tree = session.one(&["write-tree"])?;
    if !oid(&tree, hash_len) || tree == parent_tree {
        return Err(fail());
    }
    let identity = if let Some(identity) = host_identity {
        identity.environment()
    } else {
        let author = session.one(&["var", "GIT_AUTHOR_IDENT"])?;
        let committer = session.one(&["var", "GIT_COMMITTER_IDENT"])?;
        let mut identity = identity_env("AUTHOR", &author, policy.verified_owner_noreply)?;
        identity.extend(identity_env(
            "COMMITTER",
            &committer,
            policy.verified_owner_noreply,
        )?);
        identity
    };
    let mut message = input.message.as_bytes().to_vec();
    message.push(b'\n');
    let candidate = line(&session.git(
        vec![
            "commit-tree".into(),
            tree.clone(),
            "-p".into(),
            parent.clone(),
        ],
        Some(message),
        &identity,
    )?)?
    .to_owned();
    if !oid(&candidate, hash_len) {
        return Err(fail());
    }
    private.require_identity().map_err(fs)?;
    let info = private.root().stat_at("index").map_err(fs)?;
    let prepared = private
        .root()
        .read_file_at_identity("index", MAX_INDEX, info.info.identity)
        .map_err(fs)?;
    let journal = CommitJournal {
        schema_version: 2,
        binding: binding.clone(),
        input: input.clone(),
        input_digest: commit::input_digest(input)?,
        original_index_digest: commit::digest(original),
        prepared_index_digest: commit::digest(&prepared),
        tree,
        parent,
        candidate,
        branch,
        operation_token: token.into(),
    };
    Ok((journal, prepared))
}

fn valid_noreply(email: &str) -> bool {
    email
        .strip_suffix("@users.noreply.github.com")
        .is_some_and(|local| {
            !local.is_empty()
                && local
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'_' | b'.'))
        })
}

fn identity_env(
    role: &str,
    ident: &str,
    verified: Option<&str>,
) -> Result<Vec<(String, String)>, CommitError> {
    if ident.len() > 1024 || ident.contains(['\n', '\r', '\0']) {
        return Err(fail());
    }
    let (name, rest) = ident.rsplit_once(" <").ok_or_else(fail)?;
    let (email, date) = rest.split_once("> ").ok_or_else(fail)?;
    if name.is_empty()
        || name.contains(['<', '>'])
        || email.contains(['<', '>', ' '])
        || (!email.is_empty() && Some(email) != verified)
        || date.is_empty()
    {
        return Err(fail());
    }
    Ok(vec![
        (format!("GIT_{role}_NAME"), name.into()),
        (format!("GIT_{role}_EMAIL"), email.into()),
        (format!("GIT_{role}_DATE"), date.into()),
    ])
}
