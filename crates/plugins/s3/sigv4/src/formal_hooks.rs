//! Feature-gated access to production timestamp parsing.

/// Parse an AWS timestamp into Unix seconds.
pub fn parse_timestamp(value: &str) -> Result<i64, super::SigV4Error> {
    super::parse_timestamp(value).map(|timestamp| timestamp.timestamp())
}

/// Construct a synthetic presigned-request MAC for differential fixtures.
pub fn request_signature(
    request: &super::SigningRequest,
    secret: &[u8],
    signed_headers: &[&str],
    payload: &str,
) -> Result<String, super::SigV4Error> {
    super::request_signature(
        request,
        secret,
        "20200101",
        "20200101T000000Z",
        "us-east-1",
        signed_headers,
        payload,
    )
}
