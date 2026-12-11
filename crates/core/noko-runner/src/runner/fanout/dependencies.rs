//! Immutable dependency graph planning and pure readiness decisions.
use super::{FanoutWave, WaveError, items, make_wave};
use noko_session::{LocalFanoutReceipt, LocalFanoutStatus, dispatch_digest};
use noko_workflow::fanout::{
    Branch, FanoutDeclaration, FanoutError, FanoutFailurePolicy, extract_items, extract_pointer,
    select_wave, validate_declaration,
};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, HashSet};

/// A branch with dependencies partitioned by completion at pin time.
#[derive(Debug, Clone, PartialEq)]
pub struct PinnedBranch {
    pub index: usize,
    pub id: String,
    pub item: Value,
    pub depends_on: Vec<String>,
    pub pre_completed_depends_on: Vec<String>,
}
/// All branches that still require execution.
#[derive(Debug, Clone, PartialEq)]
pub struct PinnedGraph {
    pub branches: Vec<PinnedBranch>,
    pub completed_branch_ids_digest: Option<String>,
}
/// Validate and pin the complete remaining graph in input order.
pub fn plan_graph(
    declaration: &FanoutDeclaration,
    input: &Value,
) -> Result<PinnedGraph, WaveError> {
    validate_declaration(declaration)?;
    let items = items::items(declaration, input)?;
    let mut completed = BTreeSet::new();
    let mut digest = None;
    let branches = if let Some(deps) = &declaration.dependencies {
        if let Some(pointer) = &deps.completed_branch_ids_from {
            let values = extract_items(input, pointer)?;
            for value in values {
                let id = value
                    .as_str()
                    .filter(|id| !id.is_empty() && id.len() <= 128)
                    .ok_or(WaveError::AmbiguousBranches)?;
                if !completed.insert(id.to_owned()) {
                    return Err(WaveError::AmbiguousBranches);
                }
            }
            digest = Some(dispatch_digest(&serde_json::json!(completed)));
        }
        items
            .iter()
            .map(|item| {
                let id = extract_pointer(item, &deps.branch_id_from)?
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .ok_or(WaveError::AmbiguousBranches)?
                    .to_owned();
                let depends_on = extract_items(item, &deps.depends_on_from)?
                    .iter()
                    .map(|v| {
                        v.as_str()
                            .filter(|s| !s.is_empty())
                            .map(str::to_owned)
                            .ok_or(WaveError::AmbiguousBranches)
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                Ok(Branch { id, depends_on })
            })
            .collect::<Result<Vec<_>, WaveError>>()?
    } else if declaration.branches.is_empty() {
        items::expand(items.len())
    } else {
        if declaration.branches.len() != items.len() {
            return Err(WaveError::AmbiguousBranches);
        }
        declaration.branches.clone()
    };
    for branch in &branches {
        if branch.id.is_empty()
            || branch.id.len() > 128
            || branch.depends_on.len() > 255
            || branch
                .depends_on
                .iter()
                .any(|id| id.is_empty() || id.len() > 128)
            || branch.depends_on.iter().collect::<HashSet<_>>().len() != branch.depends_on.len()
        {
            return Err(WaveError::AmbiguousBranches);
        }
    }
    let ids: HashSet<_> = branches.iter().map(|branch| &branch.id).collect();
    for id in &completed {
        if !ids.contains(id) {
            return Err(FanoutError::UnknownDependency(id.clone()).into());
        }
    }
    select_wave(&branches, &BTreeSet::new())?;
    let branches = branches
        .into_iter()
        .zip(items)
        .enumerate()
        .filter_map(|(index, (branch, item))| {
            if completed.contains(&branch.id) {
                return None;
            }
            let (pre_completed_depends_on, depends_on) = branch
                .depends_on
                .into_iter()
                .partition(|id| completed.contains(id));
            Some(PinnedBranch {
                index,
                id: branch.id,
                item: item.clone(),
                depends_on,
                pre_completed_depends_on,
            })
        })
        .collect();
    Ok(PinnedGraph {
        branches,
        completed_branch_ids_digest: digest,
    })
}
/// Return unreceipted branches whose in-graph dependencies completed.
pub fn ready(graph: &PinnedGraph, receipts: &BTreeMap<String, LocalFanoutReceipt>) -> Vec<String> {
    graph
        .branches
        .iter()
        .filter(|b| {
            !receipts.contains_key(&b.id)
                && b.depends_on.iter().all(|id| {
                    receipts
                        .get(id)
                        .is_some_and(|r| r.status == LocalFanoutStatus::Completed)
                })
        })
        .map(|b| b.id.clone())
        .collect()
}
fn failure(receipt: Option<&LocalFanoutReceipt>) -> bool {
    receipt.is_some_and(|r| r.status != LocalFanoutStatus::Completed)
}
/// Return unreceipted branches blocked by failure under the selected policy.
pub fn blocked(
    policy: FanoutFailurePolicy,
    graph: &PinnedGraph,
    receipts: &BTreeMap<String, LocalFanoutReceipt>,
) -> Vec<String> {
    let fail_fast = policy == FanoutFailurePolicy::FailFast
        && graph.branches.iter().any(|b| failure(receipts.get(&b.id)));
    graph
        .branches
        .iter()
        .filter(|b| {
            !receipts.contains_key(&b.id)
                && (fail_fast || b.depends_on.iter().any(|id| failure(receipts.get(id))))
        })
        .map(|b| b.id.clone())
        .collect()
}
/// Plan the entire remaining graph for one durable publication.
pub fn plan_local_wave(
    declaration: &FanoutDeclaration,
    input: &Value,
    max_concurrency: usize,
) -> Result<FanoutWave, WaveError> {
    make_wave(
        declaration,
        input,
        max_concurrency,
        plan_graph(declaration, input)?,
        None,
    )
}
