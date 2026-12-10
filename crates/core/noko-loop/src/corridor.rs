//! Terminal corridor and reserve calculations.
//!
//! [`select_terminal_corridor`] is the forward topology query modeled by
//! `WorkflowGraph.lean`; the runtime does not use it. The runtime selector
//! (Riela `LoopTerminalCorridor`) is [`select_gate_corridor`], modeled by
//! `LoopConvergence.lean`.
use noko_workflow::{
    model::{StepId, TransitionTarget, WorkflowDefinition, WorkflowGraph, is_unconditional_label},
    step_policy::is_gate_step,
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
/// Gate steps in the Riela sense: a step `gateId` or `role: "gate"`.
#[must_use]
pub fn collect_gate_step_ids(def: &WorkflowDefinition) -> BTreeSet<StepId> {
    def.steps()
        .iter()
        .filter(|step| is_gate_step(step))
        .map(|step| step.id.clone())
        .collect()
}
fn targets_from<'a>(
    graph: &'a WorkflowGraph,
    origin: &StepId,
    selected: Option<&[&'a TransitionTarget]>,
    step: &StepId,
) -> Vec<&'a TransitionTarget> {
    match selected {
        Some(selected) if step == origin => selected.to_vec(),
        _ => outgoing(graph, step),
    }
}
fn local_target(target: &TransitionTarget) -> Option<&StepId> {
    match target {
        TransitionTarget::Local { to_step_id, .. } => Some(to_step_id),
        _ => None,
    }
}
/// Known steps reachable over local edges, honoring `selected` at `origin`.
fn reachable<'a>(
    graph: &'a WorkflowGraph,
    origin: &StepId,
    selected: Option<&[&'a TransitionTarget]>,
) -> BTreeSet<StepId> {
    let mut pending = vec![origin.clone()];
    let mut visited = BTreeSet::new();
    while let Some(id) = pending.pop() {
        if !graph.steps.contains(&id) || !visited.insert(id.clone()) {
            continue;
        }
        pending.extend(
            targets_from(graph, origin, selected, &id)
                .into_iter()
                .filter_map(local_target)
                .cloned(),
        );
    }
    visited
}
/// Whether a workflow, resume or fanout dispatch is reachable from `origin`.
#[must_use]
pub fn has_reachable_dispatch_boundary<'a>(
    graph: &'a WorkflowGraph,
    origin: &StepId,
    selected: Option<&[&'a TransitionTarget]>,
) -> bool {
    reachable(graph, origin, selected).iter().any(|step| {
        targets_from(graph, origin, selected, step)
            .into_iter()
            .any(|target| local_target(target).is_none())
    })
}
/// Grow a corridor backwards from a sink over forced, non-gate predecessors.
fn ending_at(graph: &WorkflowGraph, gates: &BTreeSet<StepId>, sink: StepId) -> Vec<StepId> {
    let mut steps = vec![sink.clone()];
    let mut current = sink;
    loop {
        let mut incoming = graph.transitions.iter().filter(|t| {
            graph.steps.contains(&t.from_step_id) && local_target(&t.target) == Some(&current)
        });
        let (Some(edge), None) = (incoming.next(), incoming.next()) else {
            break;
        };
        let previous = &edge.from_step_id;
        let [only] = outgoing(graph, previous)[..] else {
            break;
        };
        // A cycle of single edges can never reach a sink; stop regardless.
        if gates.contains(previous) || local(only).is_none() || steps.contains(previous) {
            break;
        }
        current = previous.clone();
        steps.insert(0, current.clone());
    }
    steps
}
/// The single corridor shared by every sink reachable from `origin`.
#[must_use]
pub fn select_gate_corridor<'a>(
    graph: &'a WorkflowGraph,
    gates: &BTreeSet<StepId>,
    origin: &StepId,
    selected: Option<&[&'a TransitionTarget]>,
) -> Option<TerminalCorridor> {
    if !graph.steps.contains(origin) || has_reachable_dispatch_boundary(graph, origin, selected) {
        return None;
    }
    let mut corridors = reachable(graph, origin, selected)
        .into_iter()
        .filter(|step| outgoing(graph, step).is_empty())
        .map(|sink| ending_at(graph, gates, sink));
    let steps = corridors.next()?;
    if !corridors.all(|other| other == steps) {
        return None;
    }
    Some(TerminalCorridor {
        entry_step_id: steps.first()?.clone(),
        steps,
    })
}
/// Corridor used after a default-guard violation at `origin`.
#[must_use]
pub fn violation_corridor<'a>(
    graph: &'a WorkflowGraph,
    gates: &BTreeSet<StepId>,
    origin: &StepId,
    selected: &[&'a TransitionTarget],
) -> Option<TerminalCorridor> {
    if has_reachable_dispatch_boundary(graph, origin, Some(selected)) {
        return None;
    }
    select_gate_corridor(graph, gates, origin, Some(selected))
        .or_else(|| select_gate_corridor(graph, gates, origin, None))
}
#[must_use]
pub fn terminal_reserve(len: u64) -> u64 {
    len.max(3)
}
/// Default-guard terminal-step reserve decision for the corridor reachable from
/// the current step. The whole corridor must still fit in the step budget.
#[must_use]
pub fn should_redirect_to_reserve(
    maximum: u64,
    visited: u64,
    corridor_len: u64,
    acyclic_bound: Option<u64>,
    current_in_corridor: bool,
) -> bool {
    let reserved = terminal_reserve(corridor_len);
    maximum.checked_sub(visited).is_some_and(|remaining| {
        !current_in_corridor
            && reserved <= maximum
            && corridor_len <= remaining
            && remaining <= reserved
            && acyclic_bound.is_none_or(|bound| bound > remaining)
    })
}
#[must_use]
pub fn acyclic_remaining_step_bound(graph: &WorkflowGraph, from: &StepId) -> Option<usize> {
    fn walk(
        graph: &WorkflowGraph,
        id: &StepId,
        stack: &mut BTreeSet<StepId>,
        memo: &mut BTreeMap<StepId, usize>,
    ) -> Option<usize> {
        if let Some(bound) = memo.get(id) {
            return Some(*bound);
        }
        if !graph.steps.contains(id) || !stack.insert(id.clone()) {
            return None;
        }
        let mut max = 0;
        for t in outgoing(graph, id) {
            if let TransitionTarget::Local { to_step_id, .. } = t {
                max = max.max(walk(graph, to_step_id, stack, memo)?);
            }
        }
        stack.remove(id);
        memo.insert(id.clone(), max + 1);
        Some(max + 1)
    }
    walk(graph, from, &mut BTreeSet::new(), &mut BTreeMap::new())
}
