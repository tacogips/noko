//! Feature-gated access to production protocol parsers.

/// Decode a percent-encoded string with the production parser.
pub fn percent_decode(value: &str) -> Result<String, super::ProtocolError> {
    super::percent_decode(value)
}

/// Decode XML entities with the production parser.
pub fn unescape_xml(value: &str) -> Result<String, super::ProtocolError> {
    super::unescape_xml(value)
}
