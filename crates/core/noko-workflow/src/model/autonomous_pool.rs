//! Declarative autonomous pool limits and task scheduling overrides.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AutonomousProfile {
    Economy,
    Throughput,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReviewGateConfig {
    pub enabled: Option<bool>,
}

/// A role's execution target. An omitted node selects the local serve instance.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AutonomousRoleRoute {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub node: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AutonomousPoolConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<AutonomousProfile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_slots: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub global_token_budget: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_cycles: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review_gate: Option<ReviewGateConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retire_after_tasks: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_review_sla_minutes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub discovery_cadence_minutes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role_routing: Option<std::collections::BTreeMap<String, AutonomousRoleRoute>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedAutonomousPool {
    pub enabled: bool,
    pub profile: AutonomousProfile,
    pub max_slots: u32,
    pub global_token_budget: Option<u64>,
    pub max_cycles: Option<u64>,
    pub review_gate_enabled: bool,
    pub retire_after_tasks: u32,
    pub pending_review_sla_minutes: u64,
    pub discovery_cadence_minutes: Option<u64>,
    pub role_routing: std::collections::BTreeMap<String, AutonomousRoleRoute>,
}

/// Reject an autonomous pool in a standalone workflow run.
pub fn validate_direct_run_pool(pool: Option<&AutonomousPoolConfig>) -> Result<(), &'static str> {
    if pool.is_some_and(AutonomousPoolConfig::is_enabled) {
        return Err("autonomousPool is only available under noko serve");
    }
    Ok(())
}

impl AutonomousPoolConfig {
    fn is_enabled(&self) -> bool {
        self.enabled.unwrap_or(true)
    }

    /// Validate a pool specified below the host configuration boundary.
    pub fn validate_non_host(&self) -> Result<(), &'static str> {
        self.validate()?;
        if self.review_gate.as_ref().and_then(|gate| gate.enabled) == Some(false) {
            return Err("only the host may disable reviewGate");
        }
        Ok(())
    }

    pub fn validate(&self) -> Result<(), &'static str> {
        if let Some(routes) = &self.role_routing {
            for (role, route) in routes {
                if !matches!(
                    role.as_str(),
                    "planner" | "reviewer" | "worker" | "discovery"
                ) {
                    return Err("roleRouting contains an unknown role");
                }
                if route
                    .node
                    .as_ref()
                    .is_some_and(|node| node.trim().is_empty())
                {
                    return Err("roleRouting node must not be blank");
                }
            }
        }
        if self.max_slots == Some(0) {
            return Err("maxSlots must be positive");
        }
        if self.global_token_budget == Some(0) {
            return Err("globalTokenBudget must be positive");
        }
        if self.max_cycles == Some(0) {
            return Err("maxCycles must be positive");
        }
        if self.retire_after_tasks == Some(0) {
            return Err("retireAfterTasks must be positive");
        }
        if self.pending_review_sla_minutes == Some(0) {
            return Err("pendingReviewSlaMinutes must be positive");
        }
        if self.discovery_cadence_minutes == Some(0) {
            return Err("discoveryCadenceMinutes must be positive");
        }
        Ok(())
    }
}

/// Intersect ceilings; neither topic nor request can enable a host-disabled pool.
pub fn resolve_autonomous_pool(
    host: Option<&AutonomousPoolConfig>,
    topic: Option<&AutonomousPoolConfig>,
    request: Option<&AutonomousPoolConfig>,
) -> Result<ResolvedAutonomousPool, &'static str> {
    resolve_autonomous_pool_with_workflow(host, topic, None, request)
}

/// Intersect workflow defaults and run overrides with the host and topic ceilings.
pub fn resolve_autonomous_pool_with_workflow(
    host: Option<&AutonomousPoolConfig>,
    topic: Option<&AutonomousPoolConfig>,
    workflow: Option<&AutonomousPoolConfig>,
    request: Option<&AutonomousPoolConfig>,
) -> Result<ResolvedAutonomousPool, &'static str> {
    let layers = [host, topic, workflow, request];
    for p in layers.iter().flatten() {
        p.validate()?;
    }
    if topic
        .and_then(|p| p.review_gate.as_ref())
        .and_then(|g| g.enabled)
        == Some(false)
        || workflow
            .and_then(|p| p.review_gate.as_ref())
            .and_then(|g| g.enabled)
            == Some(false)
        || request
            .and_then(|p| p.review_gate.as_ref())
            .and_then(|g| g.enabled)
            == Some(false)
    {
        return Err("only the host may disable reviewGate");
    }
    let enabled = host.and_then(|p| p.enabled).unwrap_or(false)
        && topic.is_some_and(AutonomousPoolConfig::is_enabled)
        && workflow.is_none_or(AutonomousPoolConfig::is_enabled)
        && request.is_none_or(AutonomousPoolConfig::is_enabled);
    let economy = layers
        .iter()
        .flatten()
        .any(|p| p.profile == Some(AutonomousProfile::Economy));
    let profile = if economy {
        AutonomousProfile::Economy
    } else {
        AutonomousProfile::Throughput
    };
    let max_slots = layers
        .iter()
        .flatten()
        .filter_map(|p| p.max_slots)
        .min()
        .unwrap_or(1);
    let max_slots = if economy { 1 } else { max_slots };
    let global_token_budget = layers
        .iter()
        .flatten()
        .filter_map(|p| p.global_token_budget)
        .min();
    let max_cycles = layers.iter().flatten().filter_map(|p| p.max_cycles).min();
    let retire_after_tasks = layers
        .iter()
        .flatten()
        .filter_map(|p| p.retire_after_tasks)
        .min()
        .unwrap_or(5);
    let pending_review_sla_minutes = layers
        .iter()
        .flatten()
        .filter_map(|p| p.pending_review_sla_minutes)
        .min()
        .unwrap_or(30);
    let discovery_cadence_minutes = layers
        .iter()
        .flatten()
        .filter_map(|p| p.discovery_cadence_minutes)
        .max();
    Ok(ResolvedAutonomousPool {
        enabled,
        profile,
        max_slots,
        global_token_budget,
        max_cycles,
        review_gate_enabled: host
            .and_then(|p| p.review_gate.as_ref())
            .and_then(|g| g.enabled)
            .unwrap_or(true),
        retire_after_tasks,
        pending_review_sla_minutes,
        discovery_cadence_minutes,
        role_routing: layers
            .iter()
            .flatten()
            .filter_map(|p| p.role_routing.as_ref())
            .flat_map(|routes| {
                routes
                    .iter()
                    .map(|(role, route)| (role.clone(), route.clone()))
            })
            .collect(),
    })
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AutonomousTaskConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conflict_zones: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_attempts: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_merge_failures: Option<u32>,
}

// Flattened task fields share an object with other workflow fields. Deserialize
// only these known fields there; standalone task objects remain strict.
pub(super) mod flattened_task {
    use super::AutonomousTaskConfig;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Fields {
        conflict_zones: Option<Vec<String>>,
        max_attempts: Option<u32>,
        max_merge_failures: Option<u32>,
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<AutonomousTaskConfig, D::Error> {
        let fields = Fields::deserialize(d)?;
        Ok(AutonomousTaskConfig {
            conflict_zones: fields.conflict_zones,
            max_attempts: fields.max_attempts,
            max_merge_failures: fields.max_merge_failures,
        })
    }

    pub fn serialize<S: Serializer>(value: &AutonomousTaskConfig, s: S) -> Result<S::Ok, S::Error> {
        value.serialize(s)
    }
}
impl AutonomousTaskConfig {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.max_attempts == Some(0) || self.max_merge_failures == Some(0) {
            return Err("task limits must be positive");
        }
        if self
            .conflict_zones
            .as_ref()
            .is_some_and(|zones| zones.iter().any(|s| s.trim().is_empty()))
        {
            return Err("conflictZones must not contain blank entries");
        }
        Ok(())
    }
}
pub fn resolve_autonomous_task(
    defaults: Option<&AutonomousTaskConfig>,
    node: Option<&AutonomousTaskConfig>,
    step: Option<&AutonomousTaskConfig>,
) -> AutonomousTaskConfig {
    let layers = [step, node, defaults];
    AutonomousTaskConfig {
        conflict_zones: layers
            .iter()
            .flatten()
            .find_map(|p| p.conflict_zones.clone()),
        max_attempts: layers.iter().flatten().find_map(|p| p.max_attempts),
        max_merge_failures: layers.iter().flatten().find_map(|p| p.max_merge_failures),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn workflow_and_request_only_narrow_pool() {
        let host = AutonomousPoolConfig {
            enabled: Some(true),
            max_slots: Some(8),
            ..Default::default()
        };
        let topic = AutonomousPoolConfig {
            max_slots: Some(6),
            ..Default::default()
        };
        let workflow = AutonomousPoolConfig {
            max_slots: Some(4),
            ..Default::default()
        };
        let request = AutonomousPoolConfig {
            max_slots: Some(2),
            ..Default::default()
        };
        let resolve = |workflow, request| {
            resolve_autonomous_pool_with_workflow(Some(&host), Some(&topic), workflow, request)
        };
        assert_eq!(
            resolve(Some(&workflow), Some(&request)).unwrap().max_slots,
            2
        );
        let disabled = AutonomousPoolConfig {
            enabled: Some(false),
            ..Default::default()
        };
        assert!(!resolve(Some(&disabled), None).unwrap().enabled);
        assert!(!resolve(None, Some(&disabled)).unwrap().enabled);
        let ungated = AutonomousPoolConfig {
            review_gate: Some(ReviewGateConfig {
                enabled: Some(false),
            }),
            ..Default::default()
        };
        assert!(resolve(Some(&ungated), None).is_err());
        assert!(resolve(None, Some(&ungated)).is_err());
    }

    #[test]
    fn pool_ceiling_and_defaults_table() {
        let host = AutonomousPoolConfig {
            enabled: Some(true),
            profile: Some(AutonomousProfile::Economy),
            max_slots: Some(8),
            global_token_budget: Some(100),
            ..Default::default()
        };
        let topic = AutonomousPoolConfig {
            profile: Some(AutonomousProfile::Throughput),
            max_slots: Some(4),
            global_token_budget: Some(80),
            ..Default::default()
        };
        let request = AutonomousPoolConfig {
            max_slots: Some(2),
            global_token_budget: Some(90),
            ..Default::default()
        };
        let host_without_enabled = AutonomousPoolConfig::default();
        let host_without_review = AutonomousPoolConfig {
            enabled: Some(true),
            review_gate: Some(ReviewGateConfig {
                enabled: Some(false),
            }),
            ..Default::default()
        };
        let cases = [
            (None, None, None, false, 1, None, true),
            (
                Some(&host_without_enabled),
                Some(&topic),
                None,
                false,
                4,
                Some(80),
                true,
            ),
            (
                Some(&host_without_review),
                Some(&topic),
                None,
                true,
                4,
                Some(80),
                false,
            ),
            (Some(&host), None, None, false, 1, Some(100), true),
            (Some(&host), Some(&topic), None, true, 1, Some(80), true),
            (
                Some(&host),
                Some(&topic),
                Some(&request),
                true,
                1,
                Some(80),
                true,
            ),
        ];
        for (h, t, r, enabled, slots, budget, review_gate) in cases {
            let result = resolve_autonomous_pool(h, t, r).unwrap();
            assert_eq!(result.review_gate_enabled, review_gate);
            assert_eq!(
                (result.enabled, result.max_slots, result.global_token_budget),
                (enabled, slots, budget)
            );
            assert_eq!(
                (result.retire_after_tasks, result.pending_review_sla_minutes),
                (5, 30)
            );
        }
        let disabled = AutonomousPoolConfig {
            review_gate: Some(ReviewGateConfig {
                enabled: Some(false),
            }),
            ..Default::default()
        };
        assert!(resolve_autonomous_pool(Some(&host), Some(&disabled), None).is_err());
        let throughput = AutonomousPoolConfig {
            enabled: Some(true),
            profile: Some(AutonomousProfile::Throughput),
            max_slots: Some(10),
            max_cycles: Some(20),
            retire_after_tasks: Some(10),
            discovery_cadence_minutes: Some(10),
            ..Default::default()
        };
        let topic = AutonomousPoolConfig {
            max_slots: Some(6),
            max_cycles: Some(15),
            retire_after_tasks: Some(7),
            discovery_cadence_minutes: Some(20),
            ..Default::default()
        };
        let request = AutonomousPoolConfig {
            enabled: Some(false),
            max_slots: Some(4),
            max_cycles: Some(12),
            retire_after_tasks: Some(6),
            discovery_cadence_minutes: Some(15),
            ..Default::default()
        };
        let resolved =
            resolve_autonomous_pool(Some(&throughput), Some(&topic), Some(&request)).unwrap();
        assert!(!resolved.enabled);
        assert_eq!(
            (
                resolved.max_slots,
                resolved.max_cycles,
                resolved.retire_after_tasks,
                resolved.discovery_cadence_minutes
            ),
            (4, Some(12), 6, Some(20))
        );
    }

    #[test]
    fn validation_and_task_precedence_table() {
        for value in [
            json!({"maxSlots":0}),
            json!({"retireAfterTasks":0}),
            json!({"pendingReviewSlaMinutes":0}),
            json!({"discoveryCadenceMinutes":0}),
        ] {
            assert!(
                serde_json::from_value::<AutonomousPoolConfig>(value)
                    .unwrap()
                    .validate()
                    .is_err()
            );
        }
        for value in [
            json!({"profile":"unknown"}),
            json!({"enabled":"yes"}),
            json!({"bogus":1}),
        ] {
            assert!(serde_json::from_value::<AutonomousPoolConfig>(value).is_err());
        }
        assert!(serde_json::from_value::<AutonomousTaskConfig>(json!({"bogus": 1})).is_err());
        let defaults = AutonomousTaskConfig {
            max_attempts: Some(5),
            max_merge_failures: Some(4),
            ..Default::default()
        };
        let node = AutonomousTaskConfig {
            max_attempts: Some(3),
            ..Default::default()
        };
        let step = AutonomousTaskConfig {
            max_merge_failures: Some(2),
            ..Default::default()
        };
        for (n, s, attempts, failures) in [
            (None, None, 5, 4),
            (Some(&node), None, 3, 4),
            (Some(&node), Some(&step), 3, 2),
        ] {
            let resolved = resolve_autonomous_task(Some(&defaults), n, s);
            assert_eq!(
                (resolved.max_attempts, resolved.max_merge_failures),
                (Some(attempts), Some(failures))
            );
        }
    }
}
