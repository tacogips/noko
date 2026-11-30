//! Social mutations that require the authenticated account's provider ID.

use crate::{mutations::Mutation, runtime};
use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use url::Url;

/// A validated social operation. The acting user is resolved from the credential.
#[derive(Debug, Clone)]
pub struct SocialOperation {
    field: String,
    target: String,
}

/// Return the required public GraphQL argument for a social field.
#[must_use]
pub fn argument_name(field: &str) -> Option<&'static str> {
    match field {
        "repostPost" | "unrepostPost" | "bookmarkPost" | "removeBookmark" | "likePost"
        | "unlikePost" => Some("postId"),
        "followUser" | "unfollowUser" | "muteUser" | "unmuteUser" => Some("targetUserId"),
        _ => None,
    }
}

/// Return the boolean result field for a social operation.
#[must_use]
pub fn selection_field(field: &str) -> Option<&'static str> {
    match field {
        "repostPost" | "unrepostPost" => Some("reposted"),
        "bookmarkPost" | "removeBookmark" => Some("bookmarked"),
        "likePost" | "unlikePost" => Some("liked"),
        "followUser" | "unfollowUser" => Some("following"),
        "muteUser" | "unmuteUser" => Some("muting"),
        _ => None,
    }
}

fn valid_id(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit())
}

impl SocialOperation {
    /// Validate the target before performing any provider request.
    pub fn new(field: &str, target: String) -> Result<Self, XErrorCode> {
        if argument_name(field).is_none() || !valid_id(&target) {
            return Err(XErrorCode::ValidationError);
        }
        Ok(Self {
            field: field.to_owned(),
            target,
        })
    }

    fn mutation(&self, user_id: String) -> Result<Mutation, XErrorCode> {
        let target = self.target.clone();
        let mutation = match self.field.as_str() {
            "repostPost" => Mutation::Repost {
                user_id,
                post_id: target,
            },
            "unrepostPost" => Mutation::Unrepost {
                user_id,
                post_id: target,
            },
            "bookmarkPost" => Mutation::Bookmark {
                user_id,
                post_id: target,
            },
            "removeBookmark" => Mutation::RemoveBookmark {
                user_id,
                post_id: target,
            },
            "likePost" => Mutation::Like {
                user_id,
                post_id: target,
            },
            "unlikePost" => Mutation::Unlike {
                user_id,
                post_id: target,
            },
            "followUser" => Mutation::Follow {
                user_id,
                target_id: target,
            },
            "unfollowUser" => Mutation::Unfollow {
                user_id,
                target_id: target,
            },
            "muteUser" => Mutation::Mute {
                user_id,
                target_id: target,
            },
            "unmuteUser" => Mutation::Unmute {
                user_id,
                target_id: target,
            },
            _ => return Err(XErrorCode::ValidationError),
        };
        Ok(mutation)
    }

    /// Resolve the acting account and perform the mutation once within one deadline.
    pub async fn execute(
        &self,
        base_url: &str,
        token: &str,
        timeout: Duration,
    ) -> Result<Value, XErrorCode> {
        if timeout.is_zero() || token.is_empty() {
            return Err(XErrorCode::ValidationError);
        }
        let operation = async {
            let user_id = resolve_user(base_url, token, timeout).await?;
            let response =
                runtime::execute(&self.mutation(user_id)?, base_url, token, timeout).await?;
            let flag = selection_field(&self.field).ok_or(XErrorCode::ValidationError)?;
            let provider_key = if flag == "reposted" {
                "retweeted"
            } else {
                flag
            };
            let result = response
                .get("data")
                .and_then(|data| data.get(provider_key))
                .and_then(Value::as_bool)
                .ok_or(XErrorCode::UpstreamFailure)?;
            Ok(json!({"id": self.target, (flag): result}))
        };
        tokio::time::timeout(timeout, operation)
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?
    }
}

pub(crate) async fn resolve_user(
    base_url: &str,
    token: &str,
    timeout: Duration,
) -> Result<String, XErrorCode> {
    let base = Url::parse(base_url).map_err(|_| XErrorCode::ValidationError)?;
    let host = base.host_str().ok_or(XErrorCode::ValidationError)?;
    if !((base.scheme() == "https" && host == "api.x.com" && base.port().is_none())
        || (base.scheme() == "http"
            && host
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())))
        || !base.username().is_empty()
        || base.password().is_some()
        || base.query().is_some()
        || base.fragment().is_some()
    {
        return Err(XErrorCode::ValidationError);
    }
    let url = base
        .join("/2/users/me")
        .map_err(|_| XErrorCode::ValidationError)?;
    let request = http::Request::builder()
        .method("GET")
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"))
        .body(Bytes::new())
        .map_err(|_| XErrorCode::ValidationError)?;
    let client = HttpxClient::new(ClientOptions {
        timeout: Some(timeout),
        header_timeout: Some(timeout),
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    let response = client
        .execute(request, &CancellationToken::new())
        .await
        .map_err(|_| XErrorCode::NetworkFailure)?;
    if !response.status().is_success() {
        return Err(match response.status().as_u16() {
            401 => XErrorCode::AuthInvalid,
            403 => XErrorCode::PermissionDenied,
            404 => XErrorCode::ResourceNotFound,
            409 => XErrorCode::Conflict,
            429 => XErrorCode::RateLimited,
            _ => XErrorCode::UpstreamFailure,
        });
    }
    let body = read_body(response, 1024 * 1024)
        .await
        .map_err(|_| XErrorCode::UpstreamFailure)?;
    let body: Value = serde_json::from_slice(&body).map_err(|_| XErrorCode::UpstreamFailure)?;
    let id = body
        .get("data")
        .and_then(|data| data.get("id"))
        .and_then(Value::as_str)
        .filter(|id| valid_id(id))
        .ok_or(XErrorCode::UpstreamFailure)?;
    Ok(id.to_owned())
}
