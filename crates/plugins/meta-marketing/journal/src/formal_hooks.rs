//! Feature-gated broker recovery fixture.

/// Materialize a pending intent and exercise the actual recovery path.
pub async fn recover_pending(
    path: &std::path::Path,
    phase: &str,
) -> Result<bool, crate::JournalError> {
    crate::brokered::formal_recover(path, phase).await
}
