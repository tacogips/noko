//! Instagram account webhook subscription operations.
use bytes::Bytes;
use http::{Method, Request, header};
use noko_plugin_instagram_core::transport::{LoginMode, execute_once, graph_request};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

/// Supported account subscription operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SubscriptionOperation<'a> {
    List,
    Subscribe(&'a [&'a str]),
    Unsubscribe,
}

/// Build an account subscription request without embedding credentials in its URI.
pub fn subscription_request(
    mode: LoginMode,
    account_id: &str,
    token: &str,
    operation: SubscriptionOperation<'_>,
) -> Result<Request<Bytes>, &'static str> {
    if account_id.is_empty()
        || !account_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
    {
        return Err("CONFIG_INVALID");
    }
    let (method, body) = match operation {
        SubscriptionOperation::List => (Method::GET, Bytes::new()),
        SubscriptionOperation::Unsubscribe => (Method::DELETE, Bytes::new()),
        SubscriptionOperation::Subscribe(fields) => {
            if fields.is_empty()
                || fields.iter().any(|field| {
                    field.is_empty()
                        || !field
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
                })
            {
                return Err("CONFIG_INVALID");
            }
            let body = form_urlencoded::Serializer::new(String::new())
                .append_pair("subscribed_fields", &fields.join(","))
                .finish();
            (Method::POST, Bytes::from(body))
        }
    };
    let is_post = method == Method::POST;
    let mut request = graph_request(
        mode,
        method,
        &format!("{account_id}/subscribed_apps"),
        token,
        body,
    )?;
    if is_post {
        request.headers_mut().insert(
            header::CONTENT_TYPE,
            header::HeaderValue::from_static("application/x-www-form-urlencoded"),
        );
    }
    Ok(request)
}

/// Execute a subscription request once, refusing redirects and invalid JSON.
pub async fn manage_subscription(
    mode: LoginMode,
    account_id: &str,
    token: &str,
    operation: SubscriptionOperation<'_>,
    cancel: &CancellationToken,
) -> Result<Value, &'static str> {
    let request = subscription_request(mode, account_id, token, operation)?;
    #[cfg(test)]
    let request = loopback_request(request);
    execute_subscription(request, cancel).await
}

#[cfg(test)]
tokio::task_local! {
    static LOOPBACK_ORIGIN: String;
}

#[cfg(test)]
fn loopback_request(mut request: Request<Bytes>) -> Request<Bytes> {
    let _ = LOOPBACK_ORIGIN.try_with(|origin| {
        let target = request.uri().path_and_query().expect("request target");
        *request.uri_mut() = format!("{origin}{target}").parse().expect("loopback URI");
    });
    request
}

async fn execute_subscription(
    request: Request<Bytes>,
    cancel: &CancellationToken,
) -> Result<Value, &'static str> {
    let body = execute_once(request, cancel).await?;
    serde_json::from_slice(&body).map_err(|_| "DECODING_FAILED")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_are_scoped_and_credentials_stay_out_of_uri() {
        let request = subscription_request(
            LoginMode::Instagram,
            "123",
            "secret",
            SubscriptionOperation::Subscribe(&["comments", "story_insights"]),
        )
        .expect("request");
        assert_eq!(request.method(), Method::POST);
        assert_eq!(
            request.uri().to_string(),
            "https://graph.instagram.com/v26.0/123/subscribed_apps"
        );
        assert_eq!(request.headers()[header::AUTHORIZATION], "Bearer secret");
        assert_eq!(
            request.body().as_ref(),
            b"subscribed_fields=comments%2Cstory_insights"
        );
        assert!(
            subscription_request(
                LoginMode::Facebook,
                "../123",
                "token",
                SubscriptionOperation::List
            )
            .is_err()
        );
        assert!(
            subscription_request(
                LoginMode::Facebook,
                "123",
                "token",
                SubscriptionOperation::Subscribe(&["comments&access_token=x"])
            )
            .is_err()
        );
        assert!(
            subscription_request(
                LoginMode::Facebook,
                "123",
                "token",
                SubscriptionOperation::Subscribe(&[])
            )
            .is_err()
        );
        assert_eq!(
            subscription_request(
                LoginMode::Facebook,
                "123",
                "token",
                SubscriptionOperation::Unsubscribe
            )
            .expect("request")
            .method(),
            Method::DELETE
        );
    }
}

#[cfg(test)]
#[path = "subscription_wire.rs"]
mod subscription_wire;
