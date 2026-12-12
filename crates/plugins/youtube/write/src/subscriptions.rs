//! Subscription mutations with a pre-mutation channel check.
use bytes::Bytes;
use http::{Method, Request, StatusCode};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport};
use tokio_util::sync::CancellationToken;

/// Failure during subscription mutation, without exposing credential values.
#[derive(Debug, thiserror::Error)]
pub enum MutationError {
    #[error("write scope and matching authenticated channel are required")]
    PermissionDenied,
    #[error("invalid mutation request")]
    InvalidRequest,
    #[error("provider request failed")]
    Transport,
}

/// Insert a channel subscription or delete an existing subscription by ID.
pub enum SubscriptionMutation<'a> {
    Insert { channel_id: &'a str },
    Delete { subscription_id: &'a str },
}

/// Verify the authenticated channel and perform a single mutation request.
pub async fn mutate_subscription(
    client: &YouTubeTransport,
    token: &str,
    scope: YouTubeScope,
    expected_channel: &str,
    mutation: SubscriptionMutation<'_>,
    cancel: &CancellationToken,
) -> Result<(StatusCode, Vec<u8>), MutationError> {
    verify_channel(client, token, scope, expected_channel, cancel).await?;
    let mut url = url::Url::parse("https://www.googleapis.com/youtube/v3/subscriptions")
        .map_err(|_| MutationError::InvalidRequest)?;
    let (method, payload) = match mutation {
        SubscriptionMutation::Insert { channel_id } if !channel_id.is_empty() => {
            url.query_pairs_mut().append_pair("part", "snippet");
            let mut value = serde_json::json!({"snippet": {"resourceId": {"kind": "youtube#channel", "channelId": channel_id}}});
            value.sort_all_objects();
            (
                Method::POST,
                serde_json::to_vec(&value).map_err(|_| MutationError::InvalidRequest)?,
            )
        }
        SubscriptionMutation::Delete { subscription_id } if !subscription_id.is_empty() => {
            url.query_pairs_mut().append_pair("id", subscription_id);
            (Method::DELETE, Vec::new())
        }
        _ => return Err(MutationError::InvalidRequest),
    };
    let request = Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .header(http::header::CONTENT_TYPE, "application/json")
        .body(Bytes::from(payload))
        .map_err(|_| MutationError::InvalidRequest)?;
    crate::execute(client, request, cancel)
        .await
        .map_err(|_| MutationError::Transport)
}

pub(crate) async fn verify_channel(
    client: &YouTubeTransport,
    token: &str,
    scope: YouTubeScope,
    expected_channel: &str,
    cancel: &CancellationToken,
) -> Result<(), MutationError> {
    if !scope.permits_write() || token.is_empty() || expected_channel.is_empty() {
        return Err(MutationError::PermissionDenied);
    }
    let channels = Request::get("https://www.googleapis.com/youtube/v3/channels?part=id&mine=true")
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Bytes::new())
        .map_err(|_| MutationError::InvalidRequest)?;
    let (status, body) = crate::execute(client, channels, cancel)
        .await
        .map_err(|_| MutationError::Transport)?;
    if !status.is_success() {
        return Err(MutationError::PermissionDenied);
    }
    let value: serde_json::Value =
        serde_json::from_slice(&body).map_err(|_| MutationError::PermissionDenied)?;
    let ids = value
        .get("items")
        .and_then(serde_json::Value::as_array)
        .ok_or(MutationError::PermissionDenied)?;
    if ids.len() != 1
        || !ids[0]
            .get("id")
            .and_then(serde_json::Value::as_str)
            .is_some_and(|id| super::channel_matches(id, expected_channel))
    {
        return Err(MutationError::PermissionDenied);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn rejects_unprivileged_or_missing_channel_before_network() {
        let client = YouTubeTransport::default();
        let cancel = CancellationToken::new();
        let readonly = mutate_subscription(
            &client,
            "token",
            YouTubeScope::Readonly,
            "channel",
            SubscriptionMutation::Delete {
                subscription_id: "id",
            },
            &cancel,
        )
        .await;
        assert!(matches!(readonly, Err(MutationError::PermissionDenied)));
        let missing = mutate_subscription(
            &client,
            "token",
            YouTubeScope::ForceSsl,
            "",
            SubscriptionMutation::Delete {
                subscription_id: "id",
            },
            &cancel,
        )
        .await;
        assert!(matches!(missing, Err(MutationError::PermissionDenied)));
    }
}
