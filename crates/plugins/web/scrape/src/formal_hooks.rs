//! Feature-gated access to hosted scraper helpers for differential verification.

use bytes::Bytes;
use http::Request;
use url::Url;

/// Construct the same hosted request as the production fetch path.
pub fn hosted_request(
    options: &super::HostedOptions<'_>,
) -> Result<(Url, Request<Bytes>), std::io::Error> {
    super::hosted_request(options)
}

/// Decode the same hosted response as the production fetch path.
pub fn decode_hosted(backend: super::Backend, body: &[u8]) -> Result<String, std::io::Error> {
    super::decode_hosted(backend, body)
}
