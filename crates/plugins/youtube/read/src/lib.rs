#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

pub mod collect;

/// Maximum payload size for the collect workflow.
pub const COLLECT_PAYLOAD_LIMIT: usize = 8 * 1024 * 1024;

const API_ORIGIN: &str = "https://www.googleapis.com";

/// Read-only Data API resource selection.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Resource {
    Subscriptions,
    Videos,
    Channels,
    PlaylistItems,
    Captions,
}

impl Resource {
    /// Data API resource path.
    #[must_use]
    pub const fn path(self) -> &'static str {
        match self {
            Self::Subscriptions => "subscriptions",
            Self::Videos => "videos",
            Self::Channels => "channels",
            Self::PlaylistItems => "playlistItems",
            Self::Captions => "captions",
        }
    }
}

/// Videos requests must contain between one and fifty IDs.
#[must_use]
pub fn valid_video_ids(ids: &[String]) -> bool {
    (1..=50).contains(&ids.len())
        && ids.iter().all(|id| {
            id.len() == 11
                && id
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
        })
}

/// Convert read command arguments to a resource and Data API query pairs.
pub fn parse_read_args(args: &[String]) -> Result<(Resource, Vec<(String, String)>), ReadError> {
    let resource = match args.first().map(String::as_str) {
        Some("list") => Resource::Subscriptions,
        Some("videos") => Resource::Videos,
        Some("channels") => Resource::Channels,
        Some("playlist-items") => Resource::PlaylistItems,
        Some("captions") => Resource::Captions,
        _ => return Err(ReadError::InvalidRequest),
    };
    let options = &args[1..];
    let (pairs, remainder) = options.as_chunks::<2>();
    if !remainder.is_empty() {
        return Err(ReadError::InvalidRequest);
    }
    let mut query = Vec::new();
    for pair in pairs {
        if pair[1].starts_with("--") {
            return Err(ReadError::InvalidRequest);
        }
        let key = pair[0]
            .strip_prefix("--")
            .filter(|s| !s.is_empty())
            .ok_or(ReadError::InvalidRequest)?;
        query.push((key.to_owned(), pair[1].clone()));
    }
    Ok((resource, query))
}

/// Failure while constructing or executing a read-only Data API request.
#[derive(Debug, thiserror::Error)]
pub enum ReadError {
    #[error("collection limit exceeded")]
    LimitExceeded,
    #[error("invalid read request")]
    InvalidRequest,
    #[cfg(feature = "mock-provider")]
    #[error("invalid mock provider origin")]
    InvalidMockOrigin,
    #[error("provider rejected read request ({0})")]
    Provider(http::StatusCode),
    #[error("read transport failed: {0}")]
    Transport(#[from] noko_httpx::HttpxError),
}

/// Send a single GET to a fixed YouTube Data API resource.
pub async fn get_resource(
    transport: &noko_plugin_youtube_core::YouTubeTransport,
    resource: Resource,
    token: &str,
    query: &[(&str, &str)],
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), ReadError> {
    get_resource_at(transport, API_ORIGIN, resource, token, query, cancel).await
}

async fn get_resource_at(
    transport: &noko_plugin_youtube_core::YouTubeTransport,
    origin: &str,
    resource: Resource,
    token: &str,
    query: &[(&str, &str)],
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), ReadError> {
    if token.is_empty() {
        return Err(ReadError::InvalidRequest);
    }
    if resource == Resource::Videos {
        let ids: Vec<String> = query
            .iter()
            .filter(|(key, _)| *key == "id")
            .flat_map(|(_, value)| value.split(',').map(str::to_owned))
            .collect();
        if !valid_video_ids(&ids) {
            return Err(ReadError::InvalidRequest);
        }
    }
    let mut url = url::Url::parse(origin).map_err(|_| ReadError::InvalidRequest)?;
    url.set_path(&format!("/youtube/v3/{}", resource.path()));
    url.query_pairs_mut().extend_pairs(query.iter().copied());
    let header = zeroize::Zeroizing::new(format!("Bearer {token}"));
    let mut authorization =
        http::HeaderValue::from_bytes(header.as_bytes()).map_err(|_| ReadError::InvalidRequest)?;
    authorization.set_sensitive(true);
    drop(header);
    let request = http::Request::get(url.as_str())
        .header(http::header::AUTHORIZATION, authorization)
        .body(bytes::Bytes::new())
        .map_err(|_| ReadError::InvalidRequest)?;
    Ok(transport.execute(request, cancel).await?)
}

/// Send to a loopback mock provider when the test-only feature is enabled.
#[cfg(feature = "mock-provider")]
pub async fn get_resource_mock(
    transport: &noko_plugin_youtube_core::YouTubeTransport,
    origin: &str,
    resource: Resource,
    token: &str,
    query: &[(&str, &str)],
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), ReadError> {
    let endpoint =
        noko_httpx::validate_endpoint(origin).map_err(|_| ReadError::InvalidMockOrigin)?;
    let loopback = match endpoint.host() {
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        _ => false,
    };
    if endpoint.scheme() != "http" || !loopback {
        return Err(ReadError::InvalidMockOrigin);
    }
    get_resource_at(transport, origin, resource, token, query, cancel).await
}

/// Whether a credential environment key is allowed to pass into collect.
#[must_use]
pub fn collect_env_allowed(key: &str) -> bool {
    matches!(
        key,
        "YOUTUBE_GATEWAY_ACCESS_TOKEN" | "YOUTUBE_GATEWAY_TOKEN_STORE_JSON"
    )
}

/// Check the collect input budget before parsing or processing.
#[must_use]
pub const fn collect_payload_allowed(size: usize) -> bool {
    size <= COLLECT_PAYLOAD_LIMIT
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collect_limits_credentials_and_payload() {
        assert!(collect_env_allowed("YOUTUBE_GATEWAY_ACCESS_TOKEN"));
        assert!(collect_env_allowed("YOUTUBE_GATEWAY_TOKEN_STORE_JSON"));
        assert!(!collect_env_allowed("YOUTUBE_GATEWAY_CLIENT_SECRET"));
        assert!(collect_payload_allowed(COLLECT_PAYLOAD_LIMIT));
        assert!(!collect_payload_allowed(COLLECT_PAYLOAD_LIMIT + 1));
    }

    #[test]
    fn videos_enforces_id_count() {
        assert!(!valid_video_ids(&[]));
        assert!(valid_video_ids(&vec!["Abc_123-xyz".into(); 50]));
        assert!(!valid_video_ids(&vec!["Abc_123-xyz".into(); 51]));
    }

    #[test]
    fn videos_reject_invalid_id_characters_and_lengths() {
        for id in [
            "abcdefghij",
            "abcdefghijkl",
            "abcd/efghij",
            "abcd%2Fghij",
            "abcd efghij",
            "ébcdefghij",
        ] {
            assert!(!valid_video_ids(&[id.to_owned()]), "{id}");
        }
    }

    #[test]
    fn read_options_map_to_query_pairs() {
        let args = ["videos".into(), "--id".into(), "abc".into()];
        let (resource, query) = parse_read_args(&args).unwrap();
        assert_eq!(resource, Resource::Videos);
        assert_eq!(query, vec![("id".into(), "abc".into())]);
        assert!(parse_read_args(&["videos".into(), "--id".into()]).is_err());
    }
}

#[cfg(test)]
mod transport_tests;
