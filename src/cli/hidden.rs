//! Hidden worker dispatch.
pub(crate) fn known(word: &str) -> bool {
    matches!(
        word,
        "__noko-private-workflow-worker" | "__noko-node-worker"
    )
}
