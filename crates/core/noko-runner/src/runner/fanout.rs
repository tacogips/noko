//! Fail-closed planning for a single fanout wave.
//!
//! This module only plans a wave. It does not dispatch children or publish a join.

use std::collections::{BTreeSet, HashSet};

use noko_workflow::fanout::{
    Branch, FanoutDeclaration, FanoutError, extract_context, extract_items, extract_pointer,
    select_wave, validate_declaration,
};
use serde_json::Value;

const MAX_BRANCHES: usize = 10_000;
const MAX_INPUT_BYTES: usize = 16_000_000;

/// A selected item, retaining its original position in the input array.
#[derive(Debug, Clone, PartialEq)]
pub struct PlannedBranch {
    pub index: usize,
    pub id: String,
    pub item: Value,
}

/// An immutable selection. The caller must persist it before running any branch.
#[derive(Debug, Clone, PartialEq)]
pub struct FanoutWave {
    pub group_id: String,
    pub branches: Vec<PlannedBranch>,
    pub context: Option<Value>,
    pub concurrency: usize,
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
    validate_declaration(declaration)?;
    if max_concurrency == 0 {
        return Err(WaveError::InvalidConcurrency);
    }
    serde_json::to_writer(&mut Budget(MAX_INPUT_BYTES), input)
        .map_err(|_| WaveError::InputBound)?;
    let items = extract_items(
        input,
        declaration
            .items_from
            .as_deref()
            .ok_or(FanoutError::MissingDeclaration)?,
    )?;
    if items.len() > MAX_BRANCHES {
        return Err(WaveError::InputBound);
    }
    let context = declaration
        .context_from
        .as_deref()
        .map(|p| extract_context(input, p).cloned())
        .transpose()?;
    let mut completed = BTreeSet::new();
    let graph = if let Some(deps) = &declaration.dependencies {
        if !declaration.branches.is_empty() {
            return Err(WaveError::AmbiguousBranches);
        }
        if let Some(pointer) = &deps.completed_branch_ids_from {
            for id in extract_items(input, pointer)? {
                let id = id
                    .as_str()
                    .filter(|id| !id.is_empty())
                    .ok_or(WaveError::AmbiguousBranches)?;
                if !completed.insert(id.to_owned()) {
                    return Err(WaveError::AmbiguousBranches);
                }
            }
        }
        items
            .iter()
            .map(|item| {
                let id = extract_pointer(item, &deps.branch_id_from)?
                    .as_str()
                    .filter(|id| !id.is_empty())
                    .ok_or(WaveError::AmbiguousBranches)?
                    .to_owned();
                let depends_on = extract_items(item, &deps.depends_on_from)?
                    .iter()
                    .map(|value| {
                        value
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .map(str::to_owned)
                            .ok_or(WaveError::AmbiguousBranches)
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                if depends_on.iter().collect::<HashSet<_>>().len() != depends_on.len() {
                    return Err(WaveError::AmbiguousBranches);
                }
                Ok(Branch { id, depends_on })
            })
            .collect::<Result<Vec<_>, WaveError>>()?
    } else if declaration.branches.is_empty() {
        (0..items.len())
            .map(|index| Branch {
                id: index.to_string(),
                depends_on: Vec::new(),
            })
            .collect()
    } else {
        if declaration.branches.len() != items.len() {
            return Err(WaveError::AmbiguousBranches);
        }
        declaration.branches.clone()
    };
    let ids: HashSet<_> = graph.iter().map(|branch| &branch.id).collect();
    if graph.iter().any(|branch| {
        branch.id.is_empty()
            || branch.id.len() > 1024
            || branch.depends_on.iter().collect::<HashSet<_>>().len() != branch.depends_on.len()
    }) || completed.iter().any(|id| !ids.contains(id))
    {
        return Err(WaveError::AmbiguousBranches);
    }
    let selected: HashSet<_> = select_wave(&graph, &completed)?.into_iter().collect();
    let branches: Vec<_> = graph
        .into_iter()
        .zip(items)
        .enumerate()
        .filter_map(|(index, (branch, item))| {
            selected.contains(&branch.id).then(|| PlannedBranch {
                index,
                id: branch.id,
                item: item.clone(),
            })
        })
        .collect();
    let declared = declaration
        .concurrency
        .and_then(|n| usize::try_from(n).ok())
        .unwrap_or(usize::MAX);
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
    })
}

/// Convert a planned wave into concrete immutable local journal reservations.
/// Pin this result before reserving branches; retain the same value on replay.
pub fn local_journal_wave(
    wave: &FanoutWave,
    parent: &noko_session::SessionId,
    execution: &noko_session::ExecutionId,
    join: &noko_workflow::model::StepId,
    entry: &noko_workflow::model::StepId,
    input: &Value,
) -> Result<noko_session::LocalFanoutWave, noko_session::StoreError> {
    let branches = wave
        .branches
        .iter()
        .map(|branch| {
            let branch_id = format!("{}:{}{}", wave.group_id.len(), wave.group_id, branch.id);
            let key = noko_session::InvocationKey::derive(parent, execution, &branch_id);
            let child_session_id = noko_session::SessionId::new(format!("fanout-{}", key.0))
                .map_err(|_| noko_session::StoreError::InvalidId)?;
            Ok(noko_session::LocalFanoutBranch {
                index: branch.index,
                item: branch.item.clone(),
                reservation: noko_session::NestedReservation {
                    key,
                    parent_session_id: parent.clone(),
                    source_step_execution_id: execution.clone(),
                    branch_id,
                    kind: noko_session::NestedInvocationKind::Fanout,
                    child_session_id,
                    metadata: serde_json::json!({"groupId": wave.group_id, "index": branch.index}),
                },
            })
        })
        .collect::<Result<Vec<_>, noko_session::StoreError>>()?;
    Ok(noko_session::LocalFanoutWave {
        execution: execution.clone(),
        group: wave.group_id.clone(),
        join: join.clone(),
        entry: entry.clone(),
        input: input.clone(),
        context: wave.context.clone(),
        branches,
    })
}

/// Construct the same initial child snapshot on every admission replay.
pub(super) fn local_child_initial(
    parent: &noko_session::SessionSnapshot,
    wave: &noko_session::LocalFanoutWave,
    branch: &noko_session::LocalFanoutBranch,
) -> Result<noko_session::SessionSnapshot, noko_session::StoreError> {
    let started_at = parent
        .executions
        .iter()
        .find(|e| e.execution_id == wave.execution)
        .ok_or(noko_session::StoreError::InvocationConflict)?
        .started_at;
    Ok(noko_session::SessionSnapshot {
        session_id: branch.reservation.child_session_id.clone(),
        root_session_id: parent.root_session_id.clone(),
        parent_session_id: Some(parent.session_id.clone()),
        workflow_id: parent.workflow_id.clone(),
        status: noko_session::SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(wave.entry.clone()),
        created_at: started_at,
        updated_at: started_at,
        executions: Vec::new(),
        messages: Vec::new(),
        variables: serde_json::json!({"fanout": {"groupId": wave.group, "index": branch.index, "item": branch.item, "context": wave.context}}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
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
            local_journal_wave(&wave, &parent, &execution, &join, &join, &json!({})).unwrap()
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
