#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

pub mod caption;
pub mod privacy;
pub mod subscriptions;
pub mod upload;

/// Chunk size for resumable video uploads.
pub const VIDEO_CHUNK_SIZE: u64 = 8 * 1024 * 1024;
/// Maximum video size.
pub const VIDEO_SIZE_LIMIT: u64 = 256 * 1024 * 1024 * 1024;
/// Maximum caption size.
pub const CAPTION_SIZE_LIMIT: u64 = 100 * 1024 * 1024;

/// Require a nonempty authenticated channel matching the target channel.
#[must_use]
pub fn channel_matches(authenticated: &str, target: &str) -> bool {
    !authenticated.is_empty() && authenticated == target
}

/// Validate a resumable session URL before sending media to it.
#[must_use]
pub fn valid_upload_session_url(input: &str) -> bool {
    let Ok(url) = url::Url::parse(input) else {
        return false;
    };
    url.scheme() == "https"
        && url.host_str() == Some("www.googleapis.com")
        && url.path() == "/upload/youtube/v3/videos"
        && url.username().is_empty()
        && url.password().is_none()
        && url.port().is_none()
        && !input_authority_has_explicit_port(input)
}

// `url` normalizes away the default HTTPS port; reject explicit ports too.
fn input_authority_has_explicit_port(input: &str) -> bool {
    let Some((_, tail)) = input.split_once("://") else {
        return true;
    };
    let authority = tail.split(['/', '?', '#']).next().unwrap_or("");
    authority.contains('@') || authority.contains(':')
}

/// Validate upload metadata against the service limits.
#[must_use]
pub fn valid_video_upload(size: u64, title: &str, description: &str) -> bool {
    size <= VIDEO_SIZE_LIMIT
        && (1..=100).contains(&title.chars().count())
        && description.len() <= 5000
}

/// Validate caption metadata against the service limits.
#[must_use]
pub fn valid_caption_upload(size: u64, name: &str) -> bool {
    size <= CAPTION_SIZE_LIMIT && (1..=150).contains(&name.chars().count())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formal_guards_reject_bad_channels_and_upload_urls() {
        assert!(!channel_matches("", ""));
        assert!(!channel_matches("a", "b"));
        assert!(channel_matches("a", "a"));
        assert!(valid_upload_session_url(
            "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=abc"
        ));
        for url in [
            "http://www.googleapis.com/upload/youtube/v3/videos",
            "https://evil.example/upload/youtube/v3/videos",
            "https://www.googleapis.com:443/upload/youtube/v3/videos",
            "https://user@www.googleapis.com/upload/youtube/v3/videos",
            "https://@www.googleapis.com/upload/youtube/v3/videos",
            "https://www.googleapis.com/other",
        ] {
            assert!(!valid_upload_session_url(url), "{url}");
        }
    }

    #[test]
    fn upload_bounds_are_inclusive() {
        assert!(valid_video_upload(VIDEO_SIZE_LIMIT, "x", ""));
        assert!(!valid_video_upload(VIDEO_SIZE_LIMIT + 1, "x", ""));
        assert!(!valid_video_upload(0, "", ""));
        assert!(valid_caption_upload(CAPTION_SIZE_LIMIT, "x"));
        assert!(!valid_caption_upload(CAPTION_SIZE_LIMIT + 1, "x"));
        assert!(!valid_caption_upload(0, ""));
    }
}

// Keep the production request URI intact until this test-only loopback redirect.
#[cfg(test)]
tokio::task_local! { static TEST_ORIGIN: String; }

/// Loopback mock origin for the `mock-provider` test build. The binary entry
/// point reads `NOKO_YOUTUBE_MOCK_ORIGIN` and installs it here, so this library
/// never reads the process environment.
#[cfg(feature = "mock-provider")]
static MOCK_ORIGIN: std::sync::OnceLock<String> = std::sync::OnceLock::new();

/// Install the loopback mock origin (first call wins).
#[cfg(feature = "mock-provider")]
pub fn set_mock_origin(origin: String) {
    let _ = MOCK_ORIGIN.set(origin);
}

async fn execute(
    client: &noko_plugin_youtube_core::YouTubeTransport,
    request: http::Request<bytes::Bytes>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), noko_httpx::HttpxError> {
    let (status, _, body) = execute_with_headers(client, request, cancel).await?;
    Ok((status, body))
}

async fn execute_with_headers(
    client: &noko_plugin_youtube_core::YouTubeTransport,
    request: http::Request<bytes::Bytes>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, http::HeaderMap, Vec<u8>), noko_httpx::HttpxError> {
    #[cfg(feature = "mock-provider")]
    let request = {
        let mut request = request;
        if let Some(origin) = MOCK_ORIGIN.get().cloned() {
            let endpoint = noko_httpx::validate_endpoint(&origin)
                .map_err(|_| noko_httpx::HttpxError::Cancelled)?;
            let loopback = match endpoint.host() {
                Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
                Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
                _ => false,
            };
            if endpoint.scheme() != "http"
                || !loopback
                || endpoint.path() != "/"
                || endpoint.query().is_some()
                || endpoint.fragment().is_some()
                || request.uri().authority().map(|a| a.as_str()) != Some("www.googleapis.com")
                || request.uri().scheme_str() != Some("https")
            {
                return Err(noko_httpx::HttpxError::Cancelled);
            }
            let suffix = request
                .uri()
                .path_and_query()
                .ok_or(noko_httpx::HttpxError::Cancelled)?;
            *request.uri_mut() = format!("{}{suffix}", origin.trim_end_matches('/'))
                .parse()
                .map_err(|_| noko_httpx::HttpxError::Cancelled)?;
        }
        request
    };
    #[cfg(test)]
    let request = {
        let mut request = request;
        if let Ok(origin) = TEST_ORIGIN.try_with(Clone::clone) {
            let target = url::Url::parse(&origin).unwrap();
            assert_eq!(target.scheme(), "http");
            assert_eq!(target.host_str(), Some("127.0.0.1"));
            assert!(target.port().is_some());
            assert_eq!(target.path(), "/");
            assert_eq!(request.uri().scheme_str(), Some("https"));
            assert_eq!(
                request.uri().authority().unwrap().as_str(),
                "www.googleapis.com"
            );
            let suffix = request.uri().path_and_query().unwrap().as_str();
            *request.uri_mut() = format!("{origin}{suffix}").parse().unwrap();
        }
        request
    };
    client.execute_with_headers(request, cancel).await
}

#[cfg(test)]
mod wire_tests;

#[cfg(test)]
extern crate self as noko_plugin_youtube_write;

#[cfg(test)]
#[path = "../../../../../bins/noko-youtube/src/write.rs"]
mod cli_dispatch;

#[cfg(test)]
mod cli_dispatch_tests;
