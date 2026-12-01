use std::collections::BTreeMap;
use std::path::Path;

use noko_fsafe::{FsafeError, Root};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport, models::PrivacyStatus};
use noko_plugin_youtube_write::{
    CAPTION_SIZE_LIMIT,
    caption::{CaptionUpload, insert_caption},
    privacy::set_privacy,
    subscriptions::{SubscriptionMutation, mutate_subscription},
};
use tokio_util::sync::CancellationToken;

/// Dispatch the full binary's supported write commands. Errors never include provider data.
pub async fn dispatch(
    args: &[String],
    token: &str,
    client: &YouTubeTransport,
    cancel: &CancellationToken,
) -> Result<String, &'static str> {
    let command = args
        .first()
        .map(String::as_str)
        .ok_or("invalid write options")?;
    if command == "video-upload" {
        return Err("command is not implemented yet");
    }
    let mut options = BTreeMap::new();
    let (pairs, remainder) = args[1..].as_chunks::<2>();
    for pair in pairs {
        if !pair[0].starts_with("--")
            || pair[1].is_empty()
            || options.insert(pair[0].as_str(), pair[1].as_str()).is_some()
        {
            return Err("invalid write options");
        }
    }
    if !remainder.is_empty() {
        return Err("invalid write options");
    }
    let take = |key| options.get(key).copied().ok_or("invalid write options");
    if take("--scope")? != "force-ssl" || token.is_empty() {
        return Err("write scope and access token are required");
    }
    let expected = take("--expected-channel")?;
    let scope = YouTubeScope::ForceSsl;
    let result = match command {
        "insert" if options.len() == 3 => {
            mutate_subscription(
                client,
                token,
                scope,
                expected,
                SubscriptionMutation::Insert {
                    channel_id: take("--channel-id")?,
                },
                cancel,
            )
            .await
        }
        "delete" if options.len() == 3 => {
            mutate_subscription(
                client,
                token,
                scope,
                expected,
                SubscriptionMutation::Delete {
                    subscription_id: take("--subscription-id")?,
                },
                cancel,
            )
            .await
        }
        "video-privacy" if options.len() == 4 => {
            let privacy = match take("--privacy")? {
                "private" => PrivacyStatus::Private,
                "public" => PrivacyStatus::Public,
                "unlisted" => PrivacyStatus::Unlisted,
                _ => return Err("invalid write options"),
            };
            set_privacy(
                client,
                token,
                scope,
                expected,
                take("--video-id")?,
                privacy,
                cancel,
            )
            .await
        }
        "caption-upload" if options.len() == 7 => {
            let video_id = take("--video-id")?;
            let name = take("--name")?;
            let language = take("--language")?;
            let media_type = take("--media-type")?;
            let data = read_caption(Path::new(take("--file")?))?;
            insert_caption(
                client,
                token,
                scope,
                &CaptionUpload {
                    expected_channel: expected,
                    video_id,
                    name,
                    language,
                    media_type,
                    data: &data,
                },
                cancel,
            )
            .await
        }
        _ => return Err("invalid write options"),
    }
    .map_err(|_| "write request failed")?;
    if !result.0.is_success() {
        return Err("provider rejected write request");
    }
    String::from_utf8(result.1).map_err(|_| "provider returned invalid UTF-8")
}

fn read_caption(path: &Path) -> Result<Vec<u8>, &'static str> {
    const UNREADABLE: &str = "cannot read caption file";
    let path = path.canonicalize().map_err(|_| UNREADABLE)?;
    let parent = path.parent().ok_or(UNREADABLE)?;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(UNREADABLE)?;
    Root::open(parent, true, None)
        .and_then(|root| root.read_file(name, CAPTION_SIZE_LIMIT))
        .map_err(|error| match error {
            FsafeError::TooLarge => "caption file exceeds size limit",
            _ => UNREADABLE,
        })
}
