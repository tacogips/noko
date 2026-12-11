//! Feature-gated access to writer policy decisions.

/// Test whether a parsed path belongs to the selected account.
#[must_use]
pub fn account_matches_path(account: &str, path: &noko_plugin_meta_core::GraphPath) -> bool {
    crate::brokered::account_matches_path(account, path)
}

/// Convert a journal state to its production command result.
#[cfg(unix)]
#[must_use]
pub fn result_for_state(state: noko_plugin_meta_journal::MutationState) -> crate::CommandResult {
    crate::brokered::result_for_state(state)
}
