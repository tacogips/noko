//! Narrow access to the unfiltered catalog for the formal oracle.

/// Return the operation catalog before role filtering.
#[must_use]
pub fn catalog() -> Vec<crate::SchemaEntry> {
    crate::operations::catalog()
}
