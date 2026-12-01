//! Shared admission and runtime checks for local fanout publication.

use noko_workflow::fanout::FanoutDeclaration;

pub(crate) fn unsupported_local_fanout(
    decl: &FanoutDeclaration,
    external: bool,
) -> Option<&'static str> {
    if external {
        Some("external")
    } else if decl.write_ownership.is_some() {
        Some("write_ownership")
    } else if decl.change_tracking.is_some() {
        Some("change_tracking")
    } else if decl.failure_policy.is_some() {
        Some("failure_policy")
    } else if decl.concurrency.is_some_and(|limit| limit > 1) {
        Some("concurrency")
    } else if decl.dependencies.is_some() {
        Some("dependencies")
    } else if decl.item_variable.is_some() {
        Some("item_variable")
    } else if !decl.include_step_outputs.is_empty() {
        Some("include_step_outputs")
    } else {
        None
    }
}
