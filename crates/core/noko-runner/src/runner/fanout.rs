//! Fail-closed planning for a single fanout wave.
//!
//! This module only plans a wave. It does not dispatch children or publish a join.

pub mod change_evidence;
mod child_initial;
pub(super) mod concurrent;
pub mod dependencies;
mod dispatch;
pub mod external;
mod items;
pub mod policy;
pub mod step_outputs;
pub use child_initial::local_child_initial;
pub use dependencies::plan_local_wave;
pub use dispatch::local_journal_wave;

use std::collections::HashSet;

use noko_workflow::fanout::{FanoutDeclaration, FanoutError, extract_context};
use serde_json::Value;

const MAX_BRANCHES: usize = 256;
const MAX_INPUT_BYTES: usize = 16_000_000;

/// A selected item, retaining its original position in the input array.
#[derive(Debug, Clone, PartialEq)]
pub struct PlannedBranch {
    pub index: usize,
    pub id: String,
    pub item: Value,
    pub depends_on: Vec<String>,
    pub pre_completed_depends_on: Vec<String>,
}

/// An immutable selection. The caller must persist it before running any branch.
#[derive(Debug, Clone, PartialEq)]
pub struct FanoutWave {
    pub group_id: String,
    pub branches: Vec<PlannedBranch>,
    pub context: Option<Value>,
    pub concurrency: usize,
    pub completed_branch_ids_digest: Option<String>,
}

/// A declaration or input that cannot be planned safely.
#[derive(Debug, thiserror::Error)]
pub enum WaveError {
    #[error(transparent)]
    Declaration(#[from] FanoutError),
    #[error("fanout input exceeds its bound")]
    InputBound,
    #[error("fanout branch identities or dependencies are ambiguous")]
    AmbiguousBranches,
    #[error("fanout branch input conflicts with existing variables")]
    InvalidBranchInput,
    #[error("fanout step output is unknown")]
    UnknownStepOutput,
    #[error("declared fanout step output is missing")]
    MissingStepOutput,
    #[error("included fanout step outputs exceed 1 MiB")]
    StepOutputsTooLarge,
    #[error("fanout concurrency limit must be positive")]
    InvalidConcurrency,
}

struct Budget(usize);
impl std::io::Write for Budget {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0 = self
            .0
            .checked_sub(buf.len())
            .ok_or_else(|| std::io::Error::other("fanout input too large"))?;
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Resolve and validate a wave before any journal mutation or child effects.
///
/// Explicit branch declarations map one-to-one to input items in order. Dynamic
/// dependency declarations instead extract one distinct ID and dependency list
/// from each item. Completed IDs must belong to the same declared graph.
pub fn plan_wave(
    declaration: &FanoutDeclaration,
    input: &Value,
    max_concurrency: usize,
) -> Result<FanoutWave, WaveError> {
    let graph = dependencies::plan_graph(declaration, input)?;
    let selected: HashSet<_> = dependencies::ready(&graph, &Default::default())
        .into_iter()
        .collect();
    make_wave(declaration, input, max_concurrency, graph, Some(&selected))
}

fn make_wave(
    declaration: &FanoutDeclaration,
    input: &Value,
    max_concurrency: usize,
    graph: dependencies::PinnedGraph,
    selected: Option<&HashSet<String>>,
) -> Result<FanoutWave, WaveError> {
    if max_concurrency == 0 {
        return Err(WaveError::InvalidConcurrency);
    }
    let context = declaration
        .context_from
        .as_deref()
        .map(|p| extract_context(input, p).cloned())
        .transpose()?;
    let branches: Vec<_> = graph
        .branches
        .into_iter()
        .filter(|b| selected.is_none_or(|ids| ids.contains(&b.id)))
        .map(|b| PlannedBranch {
            index: b.index,
            id: b.id,
            item: b.item,
            depends_on: b.depends_on,
            pre_completed_depends_on: b.pre_completed_depends_on,
        })
        .collect();
    let declared = declaration
        .concurrency
        .and_then(|n| usize::try_from(n).ok())
        .unwrap_or(1);
    let concurrency = branches.len().max(1).min(declared).min(max_concurrency);
    let group_id = declaration
        .group_id
        .clone()
        .ok_or(FanoutError::MissingDeclaration)?;
    if group_id.len() > 1024 {
        return Err(WaveError::InputBound);
    }
    Ok(FanoutWave {
        group_id,
        branches,
        context,
        concurrency,
        completed_branch_ids_digest: graph.completed_branch_ids_digest,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::fanout::FanoutDependencies;
    use serde_json::json;

    fn declaration() -> FanoutDeclaration {
        FanoutDeclaration {
            group_id: Some("group".into()),
            items_from: Some("/items".into()),
            context_from: Some("/context".into()),
            concurrency: Some(2),
            ..Default::default()
        }
    }

    #[test]
    fn empty_and_nonempty_waves_are_ordered_and_bounded() {
        let empty = plan_wave(&declaration(), &json!({"items": [], "context": null}), 4).unwrap();
        assert!(empty.branches.is_empty());
        assert_eq!(empty.concurrency, 1);
        let wave = plan_wave(
            &declaration(),
            &json!({"items": ["a", "b", "c"], "context": {"x": 1}}),
            1,
        )
        .unwrap();
        assert_eq!(
            wave.branches
                .iter()
                .map(|b| (b.index, b.id.as_str()))
                .collect::<Vec<_>>(),
            vec![(0, "0"), (1, "1"), (2, "2")]
        );
        assert_eq!(wave.concurrency, 1);
        assert_eq!(wave.context, Some(json!({"x": 1})));
    }

    #[test]
    fn local_journal_plan_preserves_items_and_derives_stable_reservations() {
        let wave = plan_wave(
            &declaration(),
            &json!({"items":["x", {"v":2}], "context":null}),
            2,
        )
        .unwrap();
        let parent = noko_session::SessionId::new("parent").unwrap();
        let execution = noko_session::ExecutionId::new("execution").unwrap();
        let join = noko_workflow::model::StepId::new("join").unwrap();
        let planned =
            local_journal_wave(&wave, &parent, &execution, &join, &join, &json!({})).unwrap();
        assert_eq!(
            planned,
            local_journal_wave(&wave, &parent, &execution, &join, &join, &json!({}),).unwrap()
        );
        assert_eq!(planned.branches[0].item, json!("x"));
        assert_eq!(planned.branches[1].index, 1);
        assert_ne!(
            planned.branches[0].reservation.key,
            planned.branches[1].reservation.key
        );
    }

    #[test]
    fn dependencies_select_ready_items_and_reject_ambiguous_inputs() {
        let mut decl = declaration();
        decl.dependencies = Some(FanoutDependencies {
            branch_id_from: "/id".into(),
            depends_on_from: "/after".into(),
            completed_branch_ids_from: Some("/done".into()),
        });
        let input = json!({"items": [{"id":"a","after":[]},{"id":"b","after":["a"]},{"id":"c","after":[]}], "done":["a"], "context":null});
        let wave = plan_wave(&decl, &input, 4).unwrap();
        assert_eq!(
            wave.branches
                .iter()
                .map(|b| b.id.as_str())
                .collect::<Vec<_>>(),
            vec!["b", "c"]
        );
        let mut bad = input.clone();
        bad["items"][2]["id"] = json!("b");
        assert!(plan_wave(&decl, &bad, 4).is_err());
        bad = input.clone();
        bad["done"] = json!(["missing"]);
        assert!(plan_wave(&decl, &bad, 4).is_err());
        assert!(plan_wave(&decl, &input, 0).is_err());
    }
}
