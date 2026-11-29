//! Cycle-safe session tree views.
use crate::{ObserveError, ProgressDigest, summarize_snapshot};
use chrono::{DateTime, Utc};
use noko_session::{SessionId, SessionSnapshot, SnapshotLoader};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// A session and its included descendants.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RollupNode {
    pub digest: ProgressDigest,
    pub children: Vec<RollupNode>,
    pub truncated_children: bool,
}
/// A root session and optional traversal metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RollupView {
    pub root: RollupNode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub truncated: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snapshot_limit: Option<usize>,
}
struct Traversal<'a> {
    loader: &'a dyn SnapshotLoader,
    visited: BTreeSet<SessionId>,
    limit: usize,
    now: DateTime<Utc>,
    truncated: bool,
}
impl Traversal<'_> {
    fn visit(&mut self, snapshot: SessionSnapshot) -> Result<RollupNode, ObserveError> {
        self.visited.insert(snapshot.session_id.clone());
        let mut node = RollupNode {
            digest: summarize_snapshot(&snapshot, self.now),
            children: Vec::new(),
            truncated_children: false,
        };
        let mut children = self.loader.list_child_snapshots(&snapshot.session_id)?;
        children.sort_by(|a, b| {
            a.created_at
                .cmp(&b.created_at)
                .then_with(|| a.session_id.cmp(&b.session_id))
        });
        for child in children {
            if self.visited.contains(&child.session_id) {
                continue;
            }
            if self.visited.len() >= self.limit {
                node.truncated_children = true;
                self.truncated = true;
                continue;
            }
            node.children.push(self.visit(child)?);
        }
        Ok(node)
    }
}
/// Load a bounded tree, cutting repeated session identifiers globally.
pub fn rollup(
    loader: &dyn SnapshotLoader,
    root: &SessionId,
    include_children: bool,
    limit: usize,
    now: DateTime<Utc>,
) -> Result<RollupView, ObserveError> {
    if limit == 0 {
        return Err(ObserveError::InvalidLimit);
    }
    let snapshot = loader.load_snapshot(root)?;
    if !include_children {
        return Ok(RollupView {
            root: RollupNode {
                digest: summarize_snapshot(&snapshot, now),
                children: Vec::new(),
                truncated_children: false,
            },
            truncated: None,
            snapshot_limit: None,
        });
    }
    let mut traversal = Traversal {
        loader,
        visited: BTreeSet::new(),
        limit,
        now,
        truncated: false,
    };
    let root = traversal.visit(snapshot)?;
    Ok(RollupView {
        root,
        truncated: Some(traversal.truncated),
        snapshot_limit: Some(limit),
    })
}
/// Whether the entire included and untruncated subtree is terminal.
#[must_use]
pub fn is_terminal_node(node: &RollupNode) -> bool {
    node.digest.status.is_terminal()
        && !node.truncated_children
        && node.children.iter().all(is_terminal_node)
}
