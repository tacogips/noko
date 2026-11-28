//! Terminal corridor and reserve calculations.
use crate::{Metadata, StepMetadata, StepRole};
use noko_workflow::model::{
    StepId, TransitionTarget, WorkflowDefinition, WorkflowGraph, is_unconditional_label,
};
use std::collections::{BTreeMap, BTreeSet};
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalCorridor {
    pub entry_step_id: StepId,
    pub steps: Vec<StepId>,
}
fn outgoing<'a>(graph: &'a WorkflowGraph, step: &StepId) -> Vec<&'a TransitionTarget> {
    graph
        .transitions
        .iter()
        .filter(|t| &t.from_step_id == step)
        .map(|t| &t.target)
        .collect()
}
fn local(target: &TransitionTarget) -> Option<&StepId> {
    if !is_unconditional_label(target.label()) {
        return None;
    }
    match target {
        TransitionTarget::Local {
            to_step_id,
            condition,
            ..
        } if condition.as_deref().is_none_or(str::is_empty) => Some(to_step_id),
        _ => None,
    }
}
fn candidate(graph: &WorkflowGraph, start: &StepId) -> Option<Vec<StepId>> {
    let mut seen = BTreeSet::new();
    let mut chain = vec![];
    let mut current = start;
    loop {
        if !graph.steps.contains(current) || !seen.insert(current.clone()) {
            return None;
        }
        chain.push(current.clone());
        let out = outgoing(graph, current);
        if out.is_empty() {
            return Some(chain);
        }
        if out.len() != 1 {
            return None;
        }
        current = local(out[0])?;
    }
}
#[must_use]
pub fn select_terminal_corridor(
    graph: &WorkflowGraph,
    from: &StepId,
    selected: Option<&[TransitionTarget]>,
) -> Option<TerminalCorridor> {
    let targets: Vec<&TransitionTarget> =
        selected.map_or_else(|| outgoing(graph, from), |s| s.iter().collect());
    if targets.is_empty() {
        let steps = candidate(graph, from)?;
        return Some(TerminalCorridor {
            entry_step_id: from.clone(),
            steps,
        });
    }
    let chains: Vec<Vec<StepId>> = targets
        .iter()
        .map(|t| candidate(graph, local(t)?))
        .collect::<Option<_>>()?;
    let first = chains.first()?;
    let entry = first
        .iter()
        .find(|step| chains.iter().all(|chain| chain.contains(step)))?;
    let steps = candidate(graph, entry)?;
    Some(TerminalCorridor {
        entry_step_id: entry.clone(),
        steps,
    })
}
#[must_use]
pub fn collect_gate_step_ids(
    metadata: Option<&Metadata>,
    roles: Option<&BTreeMap<StepId, StepMetadata>>,
) -> BTreeSet<StepId> {
    let mut gates = BTreeSet::new();
    if let Some(m) = metadata {
        for gate in &m.gates {
            if let Ok(id) = StepId::new(&gate.step_id) {
                gates.insert(id);
            }
        }
    }
    if let Some(roles) = roles {
        gates.extend(
            roles
                .iter()
                .filter(|(_, m)| m.role == Some(StepRole::ReviewGate))
                .map(|(id, _)| id.clone()),
        );
    }
    gates
}
#[must_use]
pub fn select_terminal_corridor_excluding_gates(
    graph: &WorkflowGraph,
    from: &StepId,
    selected: Option<&[TransitionTarget]>,
    gates: &BTreeSet<StepId>,
) -> Option<TerminalCorridor> {
    let corridor = select_terminal_corridor(graph, from, selected)?;
    // A gate anywhere on a path to the common chain must not be bypassed.
    let targets: Vec<&TransitionTarget> =
        selected.map_or_else(|| outgoing(graph, from), |s| s.iter().collect());
    if targets.iter().any(|t| {
        local(t)
            .and_then(|s| candidate(graph, s))
            .is_none_or(|path| path.iter().any(|id| gates.contains(id)))
    }) || corridor.steps.iter().any(|s| gates.contains(s))
    {
        return None;
    }
    Some(corridor)
}
#[must_use]
pub fn select_definition_terminal_corridor(
    def: &WorkflowDefinition,
    from: &StepId,
    selected: Option<&[TransitionTarget]>,
    roles: Option<&BTreeMap<StepId, StepMetadata>>,
) -> Option<TerminalCorridor> {
    let graph = WorkflowGraph {
        steps: def.steps().iter().map(|s| s.id.clone()).collect(),
        transitions: def.transitions().to_vec(),
    };
    select_terminal_corridor_excluding_gates(
        &graph,
        from,
        selected,
        &collect_gate_step_ids(def.authored().loop_metadata.as_ref(), roles),
    )
}
#[must_use]
pub fn terminal_reserve(len: usize) -> usize {
    3.max(len)
}
#[must_use]
pub fn should_redirect_to_reserve(remaining: usize, len: usize) -> bool {
    remaining <= terminal_reserve(len)
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CorridorEvaluation {
    pub corridor: Option<TerminalCorridor>,
    pub route: &'static str,
    pub reserve: Option<usize>,
    pub redirect: bool,
}
#[must_use]
pub fn evaluate_terminal_corridor_reserve(
    def: &WorkflowDefinition,
    from: &StepId,
    selected: Option<&[TransitionTarget]>,
    roles: Option<&BTreeMap<StepId, StepMetadata>>,
    remaining: usize,
) -> CorridorEvaluation {
    let corridor = select_definition_terminal_corridor(def, from, selected, roles);
    let reserve = corridor.as_ref().map(|c| terminal_reserve(c.steps.len()));
    let redirect = reserve.is_some_and(|r| remaining <= r);
    let route = if corridor.is_some() {
        "loop_guard_terminal"
    } else {
        "loop_stall"
    };
    CorridorEvaluation {
        corridor,
        route,
        reserve,
        redirect,
    }
}
#[must_use]
pub fn has_reachable_dispatch_boundary(
    graph: &WorkflowGraph,
    from: &StepId,
    selected: Option<&[TransitionTarget]>,
) -> bool {
    fn walk(graph: &WorkflowGraph, target: &TransitionTarget, seen: &mut BTreeSet<StepId>) -> bool {
        match target {
            TransitionTarget::Local { to_step_id, .. } => {
                if !seen.insert(to_step_id.clone()) {
                    return false;
                }
                outgoing(graph, to_step_id)
                    .iter()
                    .any(|t| walk(graph, t, seen))
            }
            _ => true,
        }
    }
    let targets: Vec<&TransitionTarget> =
        selected.map_or_else(|| outgoing(graph, from), |s| s.iter().collect());
    let mut seen = BTreeSet::new();
    seen.insert(from.clone());
    targets.iter().any(|t| walk(graph, t, &mut seen))
}
#[must_use]
pub fn acyclic_remaining_step_bound(graph: &WorkflowGraph, from: &StepId) -> Option<usize> {
    fn walk(graph: &WorkflowGraph, id: &StepId, stack: &mut BTreeSet<StepId>) -> Option<usize> {
        if !graph.steps.contains(id) || !stack.insert(id.clone()) {
            return None;
        }
        let mut max = 0;
        for t in outgoing(graph, id) {
            if let TransitionTarget::Local { to_step_id, .. } = t {
                max = max.max(walk(graph, to_step_id, stack)?);
            }
        }
        stack.remove(id);
        Some(max + 1)
    }
    walk(graph, from, &mut BTreeSet::new())
}
