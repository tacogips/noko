#![forbid(unsafe_code)]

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
