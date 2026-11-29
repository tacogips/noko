//! Deterministic capability placement using caller-supplied observations.
use std::collections::{BTreeMap, BTreeSet};

/// A host capability snapshot; timestamps are supplied by the caller.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Host {
    pub host_id: String,
    pub observed_at_ms: i64,
    pub capacity: Option<usize>,
    pub traits: BTreeSet<String>,
    pub plugins: BTreeSet<String>,
    pub backends: BTreeSet<String>,
}
/// Required capabilities for one execution.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Requirement {
    pub id: String,
    pub required_traits: BTreeSet<String>,
    pub plugin: Option<String>,
    pub backend: Option<String>,
}
/// A successful assignment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Assignment {
    pub requirement_id: String,
    pub host_id: String,
}
/// Why a requirement could not be placed.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum PlacementError {
    #[error("host-traits-unavailable: {0}")]
    HostTraitsUnavailable(String),
    #[error("plugin-executable-unavailable: {0}")]
    PluginExecutableUnavailable(String),
    #[error("backend-unavailable: {0}")]
    BackendUnavailable(String),
}
/// Place requirements in input order; failed placement returns no assignments.
pub fn resolve(
    local: &Host,
    workers: &[Host],
    requirements: &[Requirement],
    now_ms: i64,
    maximum_age_ms: i64,
) -> Result<Vec<Assignment>, PlacementError> {
    let mut unique = BTreeMap::new();
    for worker in workers {
        if worker.host_id != local.host_id {
            unique.entry(worker.host_id.clone()).or_insert(worker);
        }
    }
    let mut hosts = Vec::with_capacity(unique.len() + 1);
    hosts.push((local, local.capacity.unwrap_or(1)));
    hosts.extend(
        unique
            .into_values()
            .map(|worker| (worker, worker.capacity.unwrap_or(0))),
    );
    let mut assignments = Vec::with_capacity(requirements.len());
    for requirement in requirements {
        let mut traits_available = false;
        let mut plugin_available = false;
        let mut selected = None;
        for (index, (host, capacity)) in hosts.iter().enumerate() {
            let age = now_ms.checked_sub(host.observed_at_ms);
            if *capacity == 0
                || !age.is_some_and(|age| age >= 0 && age < maximum_age_ms)
                || !requirement.required_traits.is_subset(&host.traits)
            {
                continue;
            }
            traits_available = true;
            if requirement
                .plugin
                .as_ref()
                .is_some_and(|plugin| !host.plugins.contains(plugin))
            {
                continue;
            }
            plugin_available = true;
            if requirement
                .backend
                .as_ref()
                .is_some_and(|backend| !host.backends.contains(backend))
            {
                continue;
            }
            selected = Some(index);
            break;
        }
        let Some(index) = selected else {
            return Err(if !traits_available {
                PlacementError::HostTraitsUnavailable(requirement.id.clone())
            } else if !plugin_available {
                PlacementError::PluginExecutableUnavailable(requirement.id.clone())
            } else {
                PlacementError::BackendUnavailable(requirement.id.clone())
            });
        };
        hosts[index].1 -= 1;
        assignments.push(Assignment {
            requirement_id: requirement.id.clone(),
            host_id: hosts[index].0.host_id.clone(),
        });
    }
    Ok(assignments)
}
