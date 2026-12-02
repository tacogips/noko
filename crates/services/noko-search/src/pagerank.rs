//! Personalized PageRank restricted to the caller-authorized induced subgraph.

use std::collections::{BTreeMap, BTreeSet};

/// Scores nodes reachable within at most two hops from the authorized seeds.
///
/// Filtering nodes and edges before any normalization enforces the invariant in
/// `TaskKnowledgeModel.unauthorized_doc_noninterference`.
#[must_use]
pub fn personalized_pagerank(
    authorized: &BTreeSet<String>,
    edges: &[(String, String)],
    seeds: &[String],
    hop_depth: usize,
) -> BTreeMap<String, f64> {
    let seeds: BTreeSet<_> = seeds
        .iter()
        .filter(|id| authorized.contains(*id))
        .cloned()
        .collect();
    if seeds.is_empty() {
        return BTreeMap::new();
    }
    let mut adjacency: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for (source, target) in edges {
        if authorized.contains(source) && authorized.contains(target) {
            adjacency
                .entry(source.clone())
                .or_default()
                .insert(target.clone());
            adjacency
                .entry(target.clone())
                .or_default()
                .insert(source.clone());
        }
    }
    let mut nodes = seeds.clone();
    let mut frontier = seeds.clone();
    for _ in 0..hop_depth.min(2) {
        let next: BTreeSet<_> = frontier
            .iter()
            .flat_map(|id| adjacency.get(id).into_iter().flatten())
            .filter(|id| !nodes.contains(*id))
            .cloned()
            .collect();
        nodes.extend(next.iter().cloned());
        frontier = next;
    }
    let seed_share = 1.0 / seeds.len() as f64;
    let mut scores: BTreeMap<_, _> = nodes
        .iter()
        .map(|id| {
            (
                id.clone(),
                if seeds.contains(id) { seed_share } else { 0.0 },
            )
        })
        .collect();
    for _ in 0..20 {
        let mut next: BTreeMap<_, _> = nodes
            .iter()
            .map(|id| {
                (
                    id.clone(),
                    if seeds.contains(id) {
                        0.15 * seed_share
                    } else {
                        0.0
                    },
                )
            })
            .collect();
        let mut dangling_mass = 0.0;
        for (id, score) in &scores {
            let neighbors: Vec<_> = adjacency
                .get(id)
                .into_iter()
                .flatten()
                .filter(|neighbor| nodes.contains(*neighbor))
                .collect();
            if neighbors.is_empty() {
                dangling_mass += score;
            } else {
                let share = 0.85 * score / neighbors.len() as f64;
                for neighbor in neighbors {
                    *next.entry(neighbor.clone()).or_default() += share;
                }
            }
        }
        let dangling_share = 0.85 * dangling_mass * seed_share;
        for seed in &seeds {
            *next.entry(seed.clone()).or_default() += dangling_share;
        }
        scores = next;
    }
    scores
}
