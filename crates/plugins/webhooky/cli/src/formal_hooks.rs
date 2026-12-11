//! Thin access to the CLI deduplication implementation for formal comparison.

/// Compute the same deduplication key used by the CLI.
pub fn cli_dedupe_key(
    source: &str,
    timestamp: i64,
    payload: &str,
) -> Result<String, serde_json::Error> {
    super::cli_dedupe_key(source, timestamp, payload)
}
