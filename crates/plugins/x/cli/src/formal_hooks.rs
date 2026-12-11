//! Feature-gated access to reader option admission for the formal harness.

/// Whether reader options pass the selected command policy.
#[must_use]
pub fn reader_options(flags: &[String], policy: &str) -> Option<bool> {
    let policy = match policy {
        "graphql" => super::ReaderOptionsPolicy::Graphql,
        "sdk" => super::ReaderOptionsPolicy::Sdk,
        "digest" => super::ReaderOptionsPolicy::Digest,
        _ => return None,
    };
    Some(super::reader_options(flags.iter(), policy).is_ok())
}
