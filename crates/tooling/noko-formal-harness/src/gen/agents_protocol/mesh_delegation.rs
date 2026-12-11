//! Generator definitions for Protocol.MeshDelegation.
// Pending: stepMainFence
// Pending: checkMeshV2Ingress
// Pending: publishBundle
// Pending: canSpawnWithPublished
// Pending: mergePolicy
// Pending: effectivePolicy
// Pending: allowsBinary
// Pending: scheduleNextFrame
// Pending: grantsExecutionAuthority
// Pending: methodStreamClass
// Pending: roleAllowedV2
// Pending: tierRank
// Pending: minTier
// Pending: maxHops

/// Boundary arguments for the function.
pub fn boundaries(_function: &str) -> Vec<serde_json::Value> {
    Vec::new()
}
/// Random argument strategy for the function.
pub fn strategy(_function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    None
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    let _ = function;
    None
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Protocol.MeshDelegation",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
