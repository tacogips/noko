use noko_formal_harness::adapter::{AdapterKind, Exemption};

// Shared with the synthetic graph regression test.
pub fn unshipped_marker_error(
    entry: &noko_formal_harness::adapter::AdapterEntry,
    graph: &noko_archtest::metadata::WorkspaceGraph,
) -> Option<String> {
    if let AdapterKind::Exempt(Exemption::Unshipped {
        ship_marker_crate, ..
    }) = entry.kind
        && graph
            .packages
            .iter()
            .any(|package| package.name == ship_marker_crate)
    {
        return Some(format!(
            "{}: unshipped marker {ship_marker_crate} is present",
            entry.module
        ));
    }
    None
}
