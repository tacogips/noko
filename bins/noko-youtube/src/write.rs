use std::collections::BTreeMap;
use std::path::Path;

use noko_fsafe::{FsafeError, Root};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport, models::PrivacyStatus};
use noko_plugin_youtube_write::{
    CAPTION_SIZE_LIMIT, VIDEO_SIZE_LIMIT,
    caption::{CaptionUpload, insert_caption},
    privacy::set_privacy,
    subscriptions::{SubscriptionMutation, mutate_subscription},
    upload::{VideoUpload, upload_video},
};
use tokio_util::sync::CancellationToken;

/// Dispatch the full binary's supported write commands. Errors never include provider data.
pub async fn dispatch(
    args: &[String],
    token: &str,
    client: &YouTubeTransport,
    cancel: &CancellationToken,
) -> Result<String, &'static str> {
    let (command, options) = parse_options(args)?;
    let take = |key| options.get(key).copied().ok_or("invalid write options");
    if take("--scope")? != "force-ssl" || token.is_empty() {
        return Err("write scope and access token are required");
    }
    let expected = take("--expected-channel")?;
    let scope = YouTubeScope::ForceSsl;
    if command == "video-upload" {
        if !(options.len() == 5 || (options.len() == 6 && options.contains_key("--description"))) {
            return Err("invalid write options");
        }
        let title = take("--title")?;
        let description = options.get("--description").copied().unwrap_or("");
        let media_type = take("--media-type")?;
        let (mut file, size) = open_video(Path::new(take("--file")?))?;
        let body = upload_video(
            client,
            token,
            scope,
            &VideoUpload {
                expected_channel: expected,
                title,
                description,
                size,
                media_type,
            },
            &mut file,
            cancel,
        )
        .await
        .map_err(|_| "write request failed")?;
        return String::from_utf8(body).map_err(|_| "provider returned invalid UTF-8");
    }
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

/// Validate write arguments before credential acquisition or provider dispatch.
pub fn validate_args(args: &[String]) -> Result<(), &'static str> {
    parse_options(args).map(|_| ())
}

fn parse_options(args: &[String]) -> Result<(&str, BTreeMap<&str, &str>), &'static str> {
    let command = args
        .first()
        .map(String::as_str)
        .ok_or("invalid write options")?;
    let required: &[&str] = match command {
        "insert" => &["--scope", "--expected-channel", "--channel-id"],
        "delete" => &["--scope", "--expected-channel", "--subscription-id"],
        "video-privacy" => &["--scope", "--expected-channel", "--video-id", "--privacy"],
        "video-upload" => &[
            "--scope",
            "--expected-channel",
            "--title",
            "--media-type",
            "--file",
        ],
        "caption-upload" => &[
            "--scope",
            "--expected-channel",
            "--video-id",
            "--name",
            "--language",
            "--media-type",
            "--file",
        ],
        _ => return Err("invalid write options"),
    };
    let mut options = BTreeMap::new();
    let (pairs, remainder) = args[1..].as_chunks::<2>();
    for pair in pairs {
        let key = pair[0].as_str();
        if !(required.contains(&key) || command == "video-upload" && key == "--description")
            || pair[1].is_empty()
            || pair[1].starts_with("--")
            || options.insert(key, pair[1].as_str()).is_some()
        {
            return Err("invalid write options");
        }
    }
    if !remainder.is_empty() || required.iter().any(|key| !options.contains_key(key)) {
        return Err("invalid write options");
    }
    Ok((command, options))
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

fn open_video(path: &Path) -> Result<(std::fs::File, u64), &'static str> {
    const UNREADABLE: &str = "cannot read video file";
    let metadata = std::fs::symlink_metadata(path).map_err(|_| UNREADABLE)?;
    if !metadata.file_type().is_file() {
        return Err(UNREADABLE);
    }
    let file = std::fs::File::open(path).map_err(|_| UNREADABLE)?;
    let metadata = file.metadata().map_err(|_| UNREADABLE)?;
    if !metadata.is_file() || metadata.len() == 0 {
        return Err(UNREADABLE);
    }
    if metadata.len() > VIDEO_SIZE_LIMIT {
        return Err("video file exceeds size limit");
    }
    Ok((file, metadata.len()))
}

#[cfg(test)]
mod option_tests {
    #[tokio::test]
    async fn flag_shaped_values_are_rejected_before_dispatch() {
        let args = [
            "insert",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "--yes",
            "--channel-id",
            "channel",
        ]
        .map(str::to_owned);
        assert_eq!(
            super::dispatch(
                &args,
                "synthetic-token",
                &noko_plugin_youtube_core::YouTubeTransport::default(),
                &tokio_util::sync::CancellationToken::new(),
            )
            .await,
            Err("invalid write options")
        );
    }
}
