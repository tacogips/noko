//! Shared, host-mediated transport rules. No process or network adapter is installed here.
use std::path::PathBuf;

/// A destination explicitly admitted by the host, after inspecting repository configuration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApprovedDestination {
    pub remote: String,
    pub branch: String,
    pub url: String,
}

/// Snapshot taken by the host before any remote operation.
#[derive(Debug, Clone)]
pub struct TransportSnapshot {
    pub destination: ApprovedDestination,
    pub head: String,
    pub expected_head: String,
    /// Empty only when neither upstream configuration field exists.
    pub tracking_ref: String,
    pub behind: u64,
    pub parents: Vec<String>,
    pub has_transport_override: bool,
}

/// The host must construct a fresh bare repository with only the source object alternate,
/// the isolated source ref, empty hooks and home, and no inherited Git configuration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Isolation {
    pub bare_repository: PathBuf,
    pub empty_home: PathBuf,
    pub source_objects: PathBuf,
    pub deadline_millis: u64,
    pub output_limit: usize,
}

/// Each method executes under the supplied isolation and bounded deadline/output. The host
/// must reject truncated, signaled, timed-out, or otherwise incomplete process results.
/// `push` is non-forced and addresses exactly the admitted URL and full branch ref.
pub trait TransportPort {
    /// Host policy must explicitly approve this exact remote, URL and branch.
    fn approve(&mut self, destination: &ApprovedDestination) -> bool;
    fn remote_tip(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
    ) -> Result<Option<String>, TransportError>;
    fn is_ancestor(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
        tip: &str,
        head: &str,
    ) -> Result<bool, TransportError>;
    fn push(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
        head: &str,
        expected_old: Option<&str>,
    ) -> Result<(), TransportError>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportError {
    Admission,
    Diverged,
    MissingBranch,
    Process,
    Postcondition,
    /// A mutation was attempted and its outcome is not proven.
    PossibleEffect,
}

/// Whether this invocation changed the remote, or merely observed the desired tip.
/// Observing a tip alone is not proof of a journal replay.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransportDisposition {
    Applied,
    AlreadyCurrent,
    /// A durable binding-specific record proves refusal before any dispatch.
    ProvenRefusal,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransportResult {
    pub disposition: TransportDisposition,
    pub created: bool,
    pub remote: String,
    pub branch: String,
    pub head: String,
}

pub(crate) fn hash(s: &str) -> bool {
    matches!(s.len(), 40 | 64)
        && s.bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}

fn branch(s: &str) -> bool {
    let Some(name) = s.strip_prefix("refs/heads/") else {
        return false;
    };
    !name.is_empty()
        && !name.starts_with('-')
        && !name.ends_with('/')
        && !name.ends_with('.')
        && !name.contains("..")
        && !name.contains("@{")
        && !name.contains("//")
        && !name
            .split('/')
            .any(|c| c.starts_with('.') || c.ends_with(".lock"))
        && !name
            .bytes()
            .any(|c| c <= b' ' || c == 127 || b"~^:?*[\\".contains(&c))
}

fn safe_url(url: &str, allow_local: bool) -> bool {
    if url.is_empty()
        || url.starts_with('-')
        || url.bytes().any(|b| b <= b' ' || b == 127)
        || url.contains("::")
    {
        return false;
    }
    if let Some(rest) = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("ssh://"))
    {
        let authority = rest.split('/').next().unwrap_or("");
        return !authority.is_empty() && !authority.contains('@') && rest.contains('/');
    }
    if url.contains("://") {
        return false;
    }
    if let Some((host, path)) = url.split_once(':') {
        return !host.is_empty()
            && !path.is_empty()
            && !host.contains('/')
            && !host.starts_with('@');
    }
    allow_local && url.starts_with('/')
}

pub(crate) fn valid_destination(d: &ApprovedDestination) -> bool {
    !d.remote.is_empty()
        && !d.remote.starts_with('-')
        && branch(&d.branch)
        && safe_url(&d.url, false)
}

pub(crate) fn admit(
    s: &TransportSnapshot,
    isolation: &Isolation,
    allowed_remotes: &[String],
    allow_local: bool,
) -> Result<(), TransportError> {
    let d = &s.destination;
    if !allowed_remotes.contains(&d.remote)
        || d.remote.is_empty()
        || d.remote.starts_with('-')
        || !branch(&d.branch)
        || (!s.tracking_ref.is_empty() && s.tracking_ref != d.branch)
        || !hash(&s.head)
        || s.head != s.expected_head
        || s.has_transport_override
        || !safe_url(&d.url, allow_local)
        || !isolation.bare_repository.is_absolute()
        || !isolation.empty_home.is_absolute()
        || !isolation.source_objects.is_absolute()
        || isolation.deadline_millis == 0
        || isolation.deadline_millis > 300_000
        || isolation.output_limit == 0
        || isolation.output_limit > 1024 * 1024
    {
        return Err(TransportError::Admission);
    }
    Ok(())
}

fn finish(
    port: &mut impl TransportPort,
    isolation: &Isolation,
    s: &TransportSnapshot,
    expected_old: Option<&str>,
) -> Result<TransportResult, TransportError> {
    port.push(isolation, &s.destination, &s.head, expected_old)
        .map_err(|_| TransportError::PossibleEffect)?;
    if port
        .remote_tip(isolation, &s.destination)
        .map_err(|_| TransportError::PossibleEffect)?
        .as_deref()
        != Some(s.head.as_str())
    {
        return Err(TransportError::PossibleEffect);
    }
    Ok(result(
        s,
        TransportDisposition::Applied,
        expected_old.is_none(),
    ))
}

fn result(
    s: &TransportSnapshot,
    disposition: TransportDisposition,
    created: bool,
) -> TransportResult {
    TransportResult {
        disposition,
        created,
        remote: s.destination.remote.clone(),
        branch: s.destination.branch.clone(),
        head: s.head.clone(),
    }
}

/// Push only to an existing branch, with the exact single-parent fast-forward precondition.
pub fn push(
    port: &mut impl TransportPort,
    isolation: &Isolation,
    s: &TransportSnapshot,
    allowed_remotes: &[String],
    allow_local: bool,
) -> Result<TransportResult, TransportError> {
    admit(s, isolation, allowed_remotes, allow_local)?;
    if !port.approve(&s.destination) {
        return Err(TransportError::Admission);
    }
    if s.tracking_ref.is_empty() {
        return Err(TransportError::Admission);
    }
    if s.behind != 0 {
        return Err(TransportError::Diverged);
    }
    let tip = port
        .remote_tip(isolation, &s.destination)?
        .ok_or(TransportError::MissingBranch)?;
    if tip == s.head {
        return Ok(result(s, TransportDisposition::AlreadyCurrent, false));
    }
    if !hash(&tip) || s.parents.len() != 1 || s.parents[0] != tip {
        return Err(TransportError::Diverged);
    }
    finish(port, isolation, s, Some(&tip))
}

/// Publish only to a host-approved branch. Existing branches require ancestry proof.
/// An exact creation grant also permits recreating a missing tracked branch.
pub fn publish(
    port: &mut impl TransportPort,
    isolation: &Isolation,
    s: &TransportSnapshot,
    allowed_remotes: &[String],
    allowed_branches: &[String],
    allow_local: bool,
    allow_create: bool,
) -> Result<TransportResult, TransportError> {
    admit(s, isolation, allowed_remotes, allow_local)?;
    if !port.approve(&s.destination) {
        return Err(TransportError::Admission);
    }
    let short = s
        .destination
        .branch
        .strip_prefix("refs/heads/")
        .ok_or(TransportError::Admission)?;
    if !allowed_branches.iter().any(|p| wildcard(p, short)) {
        return Err(TransportError::Admission);
    }
    if s.behind != 0 {
        return Err(TransportError::Diverged);
    }
    if s.tracking_ref.is_empty() && (!allow_create || !allowed_branches.iter().any(|p| p == short))
    {
        return Err(TransportError::Admission);
    }
    match port.remote_tip(isolation, &s.destination)? {
        Some(tip) if tip == s.head => Ok(result(s, TransportDisposition::AlreadyCurrent, false)),
        Some(tip) => {
            if s.tracking_ref.is_empty() {
                return Err(TransportError::Diverged);
            }
            if !hash(&tip) || !port.is_ancestor(isolation, &s.destination, &tip, &s.head)? {
                return Err(TransportError::Diverged);
            }
            finish(port, isolation, s, Some(&tip))
        }
        None if allow_create && allowed_branches.iter().any(|p| p == short) => {
            finish(port, isolation, s, None)
        }
        None => Err(TransportError::MissingBranch),
    }
}

pub(crate) fn wildcard(pattern: &str, value: &str) -> bool {
    let parts: Vec<_> = pattern.split('*').collect();
    if parts.len() == 1 {
        return pattern == value;
    }
    let Some(mut rest) = value.strip_prefix(parts[0]) else {
        return false;
    };
    for part in &parts[1..parts.len() - 1] {
        let Some(pos) = rest.find(part) else {
            return false;
        };
        rest = &rest[pos + part.len()..];
    }
    rest.ends_with(parts[parts.len() - 1])
}
