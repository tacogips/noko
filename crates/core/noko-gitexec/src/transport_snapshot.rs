//! Read-only transport admission under the repository's existing custody.
use crate::{
    ApprovedDestination, BootstrapFinalization, CommitJournal, GitInvocation, GitPlumbing,
    TransportError, TransportSnapshot,
};
use noko_fsafe::FsafeError;
use noko_procrun::{CommandSpec, RunResult};

/// Private receipt fields supplied by the runner and authenticated against the journal.
#[derive(Clone, Copy)]
pub struct CommitEvidence<'a> {
    pub journal_key: &'a str,
    pub journal_digest: &'a str,
    pub operation_token: &'a str,
    pub candidate: &'a str,
    pub branch: &'a str,
    pub execution_id: &'a str,
    pub workflow_execution_id: &'a str,
    pub workflow_id: &'a str,
    pub step_id: &'a str,
}

fn oid(s: &str, len: usize) -> bool {
    s.len() == len
        && s.bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}
fn run_git<F>(
    inv: &GitInvocation<'_>,
    run: &mut F,
    args: &[&str],
    optional: bool,
) -> Result<Option<String>, TransportError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    let args: Vec<String> = args.iter().map(|v| (*v).to_owned()).collect();
    let command = inv
        .command(
            &GitPlumbing::try_from(args.as_slice()).map_err(|_| TransportError::Admission)?,
            &[],
            run,
        )
        .map_err(|_| TransportError::Admission)?;
    let result = run(command).map_err(|_| TransportError::Process)?;
    if result.signaled
        || result.truncated
        || result.survivors != 0
        || result.stdout.len() > 1024 * 1024
        || result.stderr.len() > 1024 * 1024
    {
        return Err(TransportError::Process);
    }
    if optional && result.exit_code == 1 && result.stdout.is_empty() && result.stderr.is_empty() {
        return Ok(None);
    }
    if result.exit_code != 0 {
        return Err(TransportError::Process);
    }
    let value = std::str::from_utf8(&result.stdout)
        .map_err(|_| TransportError::Admission)?
        .strip_suffix('\n')
        .ok_or(TransportError::Admission)?;
    if value.is_empty() || value.contains(['\n', '\r', '\0']) {
        return Err(TransportError::Admission);
    }
    Ok(Some(value.to_owned()))
}
fn one<F>(inv: &GitInvocation<'_>, run: &mut F, args: &[&str]) -> Result<String, TransportError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    run_git(inv, run, args, false)?.ok_or(TransportError::Admission)
}

/// Inspect the exact local source and authenticated commit evidence while custody is held.
/// The caller must retain custody and supervisor shutdown ownership through any subsequent effect.
pub fn inspect_transport_snapshot<F>(
    locked: &BootstrapFinalization,
    inv: &GitInvocation<'_>,
    destination: &ApprovedDestination,
    evidence: &CommitEvidence<'_>,
    run: &mut F,
) -> Result<TransportSnapshot, TransportError>
where
    F: FnMut(CommandSpec) -> Result<RunResult, FsafeError>,
{
    let store = locked.store();
    if !std::ptr::eq(store, inv.store)
        || !std::ptr::eq(locked.repository(), inv.repository)
        || !oid(evidence.journal_key, 64)
        || !oid(evidence.journal_digest, 64)
        || evidence.execution_id.is_empty()
        || evidence.workflow_execution_id.is_empty()
        || evidence.workflow_id.is_empty()
        || evidence.step_id.is_empty()
    {
        return Err(TransportError::Admission);
    }
    store
        .require_repository(locked.repository())
        .map_err(|_| TransportError::Admission)?;
    let bytes = store
        .read(
            &format!("journals/{}.json", evidence.journal_key),
            128 * 1024,
        )
        .map_err(|_| TransportError::Admission)?;
    let journal: CommitJournal =
        serde_json::from_slice(&bytes).map_err(|_| TransportError::Admission)?;
    let link = store
        .read(
            &format!(
                "links/{}.json",
                crate::commit::digest(evidence.execution_id.as_bytes())
            ),
            128 * 1024,
        )
        .map_err(|_| TransportError::Admission)?;
    let link: serde_json::Value =
        serde_json::from_slice(&link).map_err(|_| TransportError::Admission)?;
    if crate::commit::digest(&bytes) != evidence.journal_digest
        || crate::commit::digest(&serde_json::to_vec(&serde_json::json!({"repository": journal.binding.repository, "workflowExecutionId": journal.binding.workflow_execution_id, "stepExecutionId": journal.binding.step_execution_id, "attempt": journal.binding.attempt, "renderedInputDigest": journal.input_digest})).map_err(|_| TransportError::Admission)?)
            != evidence.journal_key
        || crate::commit::input_digest(&journal.input).map_err(|_| TransportError::Admission)? != journal.input_digest
        || journal.schema_version != 2
        || journal.binding.repository
            != locked
                .repository()
                .paths
                .top_level
                .to_str()
                .ok_or(TransportError::Admission)?
        || journal.binding.route != "commit"
        || journal.binding.workflow_execution_id != evidence.workflow_execution_id
        || journal.binding.workflow_id != evidence.workflow_id
        || journal.binding.step_id != evidence.step_id
        || journal.binding.step_execution_id != evidence.execution_id
        || link["attempt"] != journal.binding.attempt
        || journal.candidate != evidence.candidate
        || journal.branch != evidence.branch
        || journal.operation_token != evidence.operation_token
        || link["step_execution_id"] != evidence.execution_id
        || link["journal_key"] != evidence.journal_key
        || link["journal_digest"] != evidence.journal_digest
    {
        return Err(TransportError::Admission);
    }
    let name = evidence
        .branch
        .strip_prefix("refs/heads/")
        .ok_or(TransportError::Admission)?;
    if name.is_empty()
        || !destination
            .remote
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        || destination.remote.is_empty()
    {
        return Err(TransportError::Admission);
    }
    let cfg = |key: &str| {
        vec![
            "config".to_string(),
            "--get-all".to_string(),
            key.to_string(),
        ]
    };
    let mut config = |key: String, optional: bool| {
        let a = cfg(&key);
        let refs: Vec<_> = a.iter().map(String::as_str).collect();
        run_git(inv, run, &refs, optional)
    };
    let remote = config(format!("branch.{name}.remote"), true)?;
    let merge = config(format!("branch.{name}.merge"), true)?;
    let tracked = match (remote.as_deref(), merge.as_deref()) {
        (None, None) => false,
        (Some(remote), Some(merge))
            if remote == destination.remote && merge == destination.branch =>
        {
            true
        }
        _ => return Err(TransportError::Admission),
    };
    if config(format!("remote.{}.url", destination.remote), false)?.as_deref()
        != Some(destination.url.as_str())
    {
        return Err(TransportError::Admission);
    }
    if let Some(push) = config(format!("remote.{}.pushurl", destination.remote), true)?
        && push != destination.url
    {
        return Err(TransportError::Admission);
    }
    let branch = one(inv, run, &["symbolic-ref", "--quiet", "HEAD"])?;
    let head = one(inv, run, &["rev-parse", "--verify", "HEAD^{commit}"])?;
    let len = if locked.repository().paths.object_format == "sha1" {
        40
    } else {
        64
    };
    if branch != evidence.branch || head != evidence.candidate || !oid(&head, len) {
        return Err(TransportError::Admission);
    }
    let tracking = if tracked {
        let upstream = one(
            inv,
            run,
            &["rev-parse", "--symbolic-full-name", "@{upstream}"],
        )?;
        let short = destination
            .branch
            .strip_prefix("refs/heads/")
            .ok_or(TransportError::Admission)?;
        if upstream != format!("refs/remotes/{}/{short}", destination.remote) {
            return Err(TransportError::Admission);
        }
        let tip = one(
            inv,
            run,
            &["rev-parse", "--verify", &format!("{upstream}^{{commit}}")],
        )?;
        if !oid(&tip, len) {
            return Err(TransportError::Admission);
        }
        let behind = one(
            inv,
            run,
            &["rev-list", "--count", &format!("{head}..{tip}")],
        )?
        .parse()
        .map_err(|_| TransportError::Admission)?;
        Some((upstream, tip, behind))
    } else {
        None
    };
    // Only header lines are examined; message text cannot impersonate a parent.
    let output = {
        let args: Vec<String> = ["cat-file", "-p", &head]
            .iter()
            .map(|s| (*s).into())
            .collect();
        let command = inv
            .command(
                &GitPlumbing::try_from(args.as_slice()).map_err(|_| TransportError::Admission)?,
                &[],
                run,
            )
            .map_err(|_| TransportError::Admission)?;
        let result = run(command).map_err(|_| TransportError::Process)?;
        if result.exit_code != 0 || result.signaled || result.truncated || result.survivors != 0 {
            return Err(TransportError::Process);
        }
        String::from_utf8(result.stdout).map_err(|_| TransportError::Admission)?
    };
    let mut parents = Vec::new();
    for line in output.lines().take_while(|line| !line.is_empty()) {
        if let Some(parent) = line.strip_prefix("parent ") {
            if !oid(parent, len) {
                return Err(TransportError::Admission);
            }
            parents.push(parent.to_owned());
        }
    }
    if parents.first() != Some(&journal.parent) || parents.len() != 1 {
        return Err(TransportError::Admission);
    }
    if one(inv, run, &["symbolic-ref", "--quiet", "HEAD"])? != branch
        || one(inv, run, &["rev-parse", "--verify", "HEAD^{commit}"])? != head
    {
        return Err(TransportError::Admission);
    }
    if let Some((upstream, tip, _)) = &tracking
        && one(
            inv,
            run,
            &["rev-parse", "--verify", &format!("{upstream}^{{commit}}")],
        )? != *tip
    {
        return Err(TransportError::Admission);
    }
    // Recheck both configuration fields to reject an upstream introduced during inspection.
    let remote = run_git(
        inv,
        run,
        &["config", "--get-all", &format!("branch.{name}.remote")],
        true,
    )?;
    let merge = run_git(
        inv,
        run,
        &["config", "--get-all", &format!("branch.{name}.merge")],
        true,
    )?;
    if (remote.as_deref(), merge.as_deref())
        != if tracked {
            (
                Some(destination.remote.as_str()),
                Some(destination.branch.as_str()),
            )
        } else {
            (None, None)
        }
    {
        return Err(TransportError::Admission);
    }
    Ok(TransportSnapshot {
        destination: destination.clone(),
        expected_head: evidence.candidate.into(),
        head,
        tracking_ref: if tracked {
            destination.branch.clone()
        } else {
            String::new()
        },
        behind: tracking.map_or(0, |(_, _, behind)| behind),
        parents,
        has_transport_override: false,
    })
}

#[cfg(all(test, unix))]
#[path = "transport_snapshot_tests.rs"]
mod tests;
