//! Exact-old-value ref updates. Success alone is not reflog evidence.
use crate::{CommitError, CommitJournal, GitInvocation};
use noko_fsafe::FsafeError;
use noko_procrun::{CommandSpec, RunResult};

/// Attempt one exact-old-value ref update through the caller's custody port.
///
/// The transaction cannot also `symref-verify HEAD`: Git adds its own HEAD
/// reflog update when HEAD names the updated branch, and rejects the pair as
/// multiple updates of one ref. The caller must observe that HEAD names the
/// journaled branch before and after this call; a switch in between still moves
/// only that branch, from its expected parent, and the later observation fails.
///
/// A successful result still requires independent tokened reflog and parent
/// verification before publishing an index. The host must also exclude concurrent
/// symbolic-ref replacement of the branch; `--no-deref` prevents updating its
/// target but does not establish that the named ref is direct. Any failure after handing the
/// command to the port is ambiguous: the ref may already have changed. The
/// caller must reconcile the journal rather than repeating the update blindly.
pub fn attempt_ref_cas(
    invocation: &GitInvocation<'_>,
    journal: &CommitJournal,
    environment: &[(String, String)],
    run: &mut impl FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
) -> Result<(), CommitError> {
    let len = match invocation.repository.paths.object_format.as_str() {
        "sha1" => 40,
        "sha256" => 64,
        _ => return Err(CommitError::Binding),
    };
    if !hex(&journal.parent, len)
        || !hex(&journal.candidate, len)
        || !hex(&journal.operation_token, 32)
        || !valid_branch(&journal.branch)
    {
        return Err(CommitError::Binding);
    }
    let args = vec![
        "-c".into(),
        "core.logAllRefUpdates=true".into(),
        "update-ref".into(),
        "--create-reflog".into(),
        "-m".into(),
        format!("noko-finalization:{}", journal.operation_token),
        "--stdin".into(),
        "-z".into(),
    ];
    let mut spec = invocation
        .command(
            &crate::GitPlumbing::try_from(args.as_slice()).map_err(|_| CommitError::Ambiguous)?,
            environment,
            run,
        )
        .map_err(|_| CommitError::Ambiguous)?;
    let mut stdin = Vec::new();
    for field in [
        "start".to_owned(),
        "option no-deref".to_owned(),
        format!("update {}", journal.branch),
        journal.candidate.clone(),
        journal.parent.clone(),
        "prepare".to_owned(),
        "commit".to_owned(),
    ] {
        stdin.extend_from_slice(field.as_bytes());
        stdin.push(0);
    }
    spec.stdin = Some(stdin);
    let result = run(spec).map_err(|_| CommitError::Ambiguous)?;
    if result.exit_code != 0 || result.signaled || result.truncated || result.survivors != 0 {
        return Err(CommitError::Ambiguous);
    }
    Ok(())
}

pub(crate) fn hex(value: &str, len: usize) -> bool {
    value.len() == len
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(crate) fn valid_branch(branch: &str) -> bool {
    let Some(suffix) = branch.strip_prefix("refs/heads/") else {
        return false;
    };
    !suffix.is_empty()
        && !branch.contains("..")
        && !branch.contains("@{")
        && !branch.ends_with('.')
        && !branch
            .bytes()
            .any(|b| b <= b' ' || b == 127 || b"~^:?*[\\".contains(&b))
        && branch
            .split('/')
            .all(|part| !part.is_empty() && !part.starts_with('.') && !part.ends_with(".lock"))
}

/// Parse bounded reflog evidence, requiring exact NUL framing and exact subject.
pub fn observe_reflog(
    invocation: &GitInvocation<'_>,
    journal: &CommitJournal,
    environment: &[(String, String)],
    run: &mut impl FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
) -> Result<bool, CommitError> {
    if !valid_branch(&journal.branch) || !hex(&journal.operation_token, 32) {
        return Err(CommitError::Binding);
    }
    let args = [
        "log",
        "-g",
        "-n",
        "64",
        "-z",
        "--format=%H%x00%gs",
        &journal.branch,
        "--",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect::<Vec<_>>();
    let spec = invocation
        .command(
            &crate::GitPlumbing::try_from(args.as_slice()).map_err(|_| CommitError::Ambiguous)?,
            environment,
            run,
        )
        .map_err(|_| CommitError::Ambiguous)?;
    let result = run(spec).map_err(|_| CommitError::Ambiguous)?;
    if result.exit_code != 0
        || result.signaled
        || result.truncated
        || result.survivors != 0
        || result.stdout.len() > 1024 * 1024
        || result.stderr.len() > 1024 * 1024
    {
        return Err(CommitError::Ambiguous);
    }
    if result.stdout.is_empty() {
        return Ok(false);
    }
    let data = result
        .stdout
        .strip_suffix(&[0])
        .ok_or(CommitError::Ambiguous)?;
    let text = std::str::from_utf8(data).map_err(|_| CommitError::Ambiguous)?;
    let fields: Vec<_> = text.split('\0').collect();
    if fields.len() % 2 != 0 || fields.len() > 128 {
        return Err(CommitError::Ambiguous);
    }
    let len = match invocation.repository.paths.object_format.as_str() {
        "sha1" => 40,
        "sha256" => 64,
        _ => return Err(CommitError::Binding),
    };
    let subject = format!("noko-finalization:{}", journal.operation_token);
    let mut seen = false;
    for pair in fields.as_chunks::<2>().0 {
        if !hex(pair[0], len) || pair[1].contains(['\n', '\r']) {
            return Err(CommitError::Ambiguous);
        }
        if pair[0] == journal.candidate && pair[1] == subject {
            if seen {
                return Err(CommitError::Ambiguous);
            }
            seen = true;
        }
    }
    Ok(seen)
}
