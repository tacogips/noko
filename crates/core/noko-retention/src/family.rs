//! Metadata-only whole-family terminal retention planning.
use std::collections::{BTreeMap, BTreeSet};

/// A single metadata record; no session payload is required for planning.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionMetadata {
    pub session_id: String,
    pub workflow_id: String,
    pub root_id: String,
    pub parent_id: Option<String>,
    pub statuses: Vec<SessionStatus>,
    pub updated_at: Option<i64>,
    pub result_bytes: u64,
    pub message_bytes: u64,
    pub active_lease: bool,
    pub active_task: bool,
    pub pending_handover: bool,
    pub pins: Vec<String>,
}

/// Persisted session lifecycle status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionStatus {
    Created,
    Running,
    Suspended,
    Completed,
    Failed,
    Cancelled,
}
impl SessionStatus {
    fn terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Cancelled)
    }
}

/// Why a family cannot be removed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProtectionReason {
    KeptWorkflow,
    UnresolvedLineage,
    RootOutsideScope,
    NonterminalOrConflictingStatus,
    UnknownOrFutureTimestamp,
    ActiveLease,
    ActiveWorkTask,
    PendingHandover,
    Pinned(String),
}

/// Workflow scope for retention.
#[derive(Debug, Clone)]
pub enum Scope {
    AllExcept(BTreeSet<String>),
    Explicit(BTreeSet<String>),
}
/// Select result or message byte accounting.
#[derive(Debug, Clone, Copy)]
pub enum ByteKind {
    Results,
    Messages,
}
/// Limits applied to eligible families.
#[derive(Debug, Clone)]
pub struct FamilyPolicy {
    pub max_age_seconds: Option<u64>,
    pub max_bytes: Option<u64>,
    pub family_limit: usize,
    pub scope: Scope,
    pub byte_kind: ByteKind,
}
/// A connected set of sessions with its protection decision.
#[derive(Debug, Clone)]
pub struct Family {
    pub root_id: String,
    pub members: Vec<SessionMetadata>,
    pub updated_at: Option<i64>,
    pub bytes: u64,
    pub protection: Option<ProtectionReason>,
}
/// Metadata-only selection and projected byte budget.
#[derive(Debug)]
pub struct TerminalRetentionPlan {
    pub selected: Vec<Family>,
    pub protected: Vec<Family>,
    pub before_bytes: u64,
    pub remaining_bytes: u64,
    pub work_limit_reached: bool,
}
/// Invalid bounds or inconsistent metadata.
#[derive(Debug, thiserror::Error)]
#[error("invalid retention policy or session metadata")]
pub struct InvalidPolicyOrMetadata;

/// Classify connected families and select whole families in oldest-first order.
pub fn plan_families(
    sessions: Vec<SessionMetadata>,
    policy: &FamilyPolicy,
    now: i64,
) -> Result<TerminalRetentionPlan, InvalidPolicyOrMetadata> {
    if policy.family_limit == 0
        || (policy.max_age_seconds.is_none() && policy.max_bytes.is_none())
        || policy
            .max_age_seconds
            .is_some_and(|x| !(1..=36_500 * 86_400).contains(&x))
        || policy
            .max_bytes
            .is_some_and(|x| !(1..=(1_u64 << 50)).contains(&x))
    {
        return Err(InvalidPolicyOrMetadata);
    }
    let mut index = BTreeMap::new();
    for (i, session) in sessions.iter().enumerate() {
        if index.insert(session.session_id.clone(), i).is_some() {
            return Err(InvalidPolicyOrMetadata);
        }
    }
    let mut parents: Vec<usize> = (0..sessions.len()).collect();
    fn find(parents: &[usize], mut i: usize) -> usize {
        while parents[i] != i {
            i = parents[i];
        }
        i
    }
    for (i, s) in sessions.iter().enumerate() {
        for id in std::iter::once(&s.root_id).chain(s.parent_id.iter()) {
            if let Some(&other) = index.get(id) {
                let a = find(&parents, i);
                let b = find(&parents, other);
                parents[a] = b;
            }
        }
    }
    let mut groups: BTreeMap<usize, Vec<SessionMetadata>> = BTreeMap::new();
    for (i, session) in sessions.into_iter().enumerate() {
        groups.entry(find(&parents, i)).or_default().push(session);
    }
    let mut before = 0_u64;
    let mut eligible = Vec::new();
    let mut protected = Vec::new();
    for (_, mut members) in groups {
        members.sort_by(|a, b| a.session_id.cmp(&b.session_id));
        let roots: Vec<_> = members
            .iter()
            .filter(|s| s.root_id == s.session_id && s.parent_id.is_none())
            .collect();
        let ids: BTreeSet<_> = members.iter().map(|s| s.session_id.as_str()).collect();
        let missing = members.iter().any(|s| {
            !ids.contains(s.root_id.as_str())
                || s.parent_id
                    .as_ref()
                    .is_some_and(|p| !ids.contains(p.as_str()))
        });
        let root_id = roots
            .first()
            .map_or_else(|| members[0].root_id.clone(), |r| r.session_id.clone());
        let lineage_invalid = members.iter().any(|session| {
            let mut seen = BTreeSet::new();
            let mut current = session;
            loop {
                if !seen.insert(current.session_id.as_str()) {
                    return true;
                }
                if current.session_id == root_id {
                    return current.parent_id.is_some();
                }
                let Some(parent) = &current.parent_id else {
                    return true;
                };
                let Some(next) = members
                    .iter()
                    .find(|candidate| candidate.session_id == *parent)
                else {
                    return true;
                };
                current = next;
            }
        });
        let reason = if matches!(&policy.scope, Scope::AllExcept(except) if members.iter().any(|s| except.contains(&s.workflow_id)))
        {
            Some(ProtectionReason::KeptWorkflow)
        } else if missing
            || roots.len() != 1
            || lineage_invalid
            || members.iter().any(|s| s.root_id != root_id)
        {
            Some(ProtectionReason::UnresolvedLineage)
        } else if matches!(&policy.scope, Scope::Explicit(ids) if !ids.contains(&roots[0].workflow_id))
        {
            Some(ProtectionReason::RootOutsideScope)
        } else if members
            .iter()
            .any(|s| s.statuses.len() != 1 || !s.statuses[0].terminal())
        {
            Some(ProtectionReason::NonterminalOrConflictingStatus)
        } else if members.iter().any(|s| s.updated_at.is_none_or(|t| t > now)) {
            Some(ProtectionReason::UnknownOrFutureTimestamp)
        } else if members.iter().any(|s| s.active_lease) {
            Some(ProtectionReason::ActiveLease)
        } else if members.iter().any(|s| s.active_task) {
            Some(ProtectionReason::ActiveWorkTask)
        } else if members.iter().any(|s| s.pending_handover) {
            Some(ProtectionReason::PendingHandover)
        } else {
            members
                .iter()
                .flat_map(|s| &s.pins)
                .next()
                .cloned()
                .map(ProtectionReason::Pinned)
        };
        let bytes = members
            .iter()
            .try_fold(0_u64, |n, s| {
                n.checked_add(match policy.byte_kind {
                    ByteKind::Results => s.result_bytes,
                    ByteKind::Messages => s.message_bytes,
                })
            })
            .ok_or(InvalidPolicyOrMetadata)?;
        before = before.checked_add(bytes).ok_or(InvalidPolicyOrMetadata)?;
        if before > i64::MAX as u64 {
            return Err(InvalidPolicyOrMetadata);
        }
        let updated_at = members.iter().filter_map(|s| s.updated_at).max();
        let family = Family {
            root_id,
            members,
            updated_at,
            bytes,
            protection: reason,
        };
        if family.protection.is_some() {
            protected.push(family);
        } else {
            eligible.push(family);
        }
    }
    eligible.sort_by(|a, b| {
        a.updated_at
            .cmp(&b.updated_at)
            .then_with(|| a.root_id.cmp(&b.root_id))
    });
    let mut remaining = before;
    let mut selected = Vec::new();
    let mut work_limit_reached = false;
    for family in eligible {
        if matches!(policy.byte_kind, ByteKind::Messages) && family.bytes == 0 {
            continue;
        }
        let age = policy.max_age_seconds.is_some_and(|age| {
            i128::from(family.updated_at.unwrap_or(now)) <= i128::from(now) - i128::from(age)
        });
        let cap = policy.max_bytes.is_some_and(|cap| remaining > cap);
        if age || cap {
            if selected.len() == policy.family_limit {
                work_limit_reached = true;
                break;
            }
            remaining -= family.bytes;
            selected.push(family);
        }
    }
    Ok(TerminalRetentionPlan {
        selected,
        protected,
        before_bytes: before,
        remaining_bytes: remaining,
        work_limit_reached,
    })
}
