//! Narrow access to mailbox percent decoding for the formal oracle.

/// Decode percent-encoded bytes using the mailbox parser's rules.
#[must_use]
pub fn percent_decode(input: &str) -> String {
    crate::percent_decode(input)
}
