//! Account lookup request construction.
use bytes::Bytes;
use http::{
    Request,
    header::{AUTHORIZATION, HeaderValue},
};
use noko_plugin_ganalytics_core::{resources::matches_resource_pattern, secret::SecretValue};

/// Build the `gaAccount` read request without admitting it to transport.
pub fn account_request(name: &str, token: &SecretValue) -> Result<Request<Bytes>, &'static str> {
    resource_request(name, token, "accounts/{account}")
}

fn resource_request(
    name: &str,
    token: &SecretValue,
    pattern: &str,
) -> Result<Request<Bytes>, &'static str> {
    if !matches_resource_pattern(name, &[pattern]) {
        return Err("invalid account resource name");
    }
    let mut authorization = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    authorization.set_sensitive(true);
    Request::get(format!(
        "https://analyticsadmin.googleapis.com/v1beta/{name}"
    ))
    .header(AUTHORIZATION, authorization)
    .body(Bytes::new())
    .map_err(|_| "invalid account request")
}

/// Execute an account lookup with a bounded response and fixed redirect policy.
pub async fn account_lookup(
    name: &str,
    token: &SecretValue,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value, &'static str> {
    resource_lookup(name, token, cancel, "accounts/{account}").await
}

async fn resource_lookup(
    name: &str,
    token: &SecretValue,
    cancel: &tokio_util::sync::CancellationToken,
    pattern: &str,
) -> Result<serde_json::Value, &'static str> {
    use noko_httpx::{
        ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, RedirectRules, read_body,
    };
    let request = resource_request(name, token, pattern)?;
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::Follow(RedirectRules {
            hosts: vec!["analyticsadmin.googleapis.com".into()],
            same_host_only: true,
            keep_credentials_on_same_host: true,
            resend_body: false,
            ..RedirectRules::default()
        }),
        timeout: Some(std::time::Duration::from_secs(30)),
        ..ClientOptions::default()
    });
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|_| "account request failed")?;
    if !response.status().is_success() {
        return Err("account request was rejected");
    }
    let body = read_body(response, 8 * 1024 * 1024)
        .await
        .map_err(|_| "account response could not be read")?;
    serde_json::from_slice(&body).map_err(|_| "account response was invalid JSON")
}

/// GraphQL resolver for the reader account lookup.
pub struct AccountResolver {
    pub token: SecretValue,
    pub cancel: tokio_util::sync::CancellationToken,
}

impl noko_tool_kit::graphql::Resolver for AccountResolver {
    fn resolve(
        &self,
        arguments: serde_json::Map<String, serde_json::Value>,
    ) -> noko_tool_kit::graphql::ResolverFuture<'_> {
        Box::pin(async move {
            let name = arguments
                .get("name")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| noko_tool_kit::graphql::runtime::ResolverError {
                    message: "account name is required".into(),
                    published: true,
                })?;
            account_lookup(name, &self.token, &self.cancel)
                .await
                .map_err(|message| noko_tool_kit::graphql::runtime::ResolverError {
                    message: message.into(),
                    published: true,
                })
        })
    }
}

/// GraphQL resolver for account data sharing settings.
pub struct DataSharingResolver {
    pub token: SecretValue,
    pub cancel: tokio_util::sync::CancellationToken,
}
impl noko_tool_kit::graphql::Resolver for DataSharingResolver {
    fn resolve(
        &self,
        arguments: serde_json::Map<String, serde_json::Value>,
    ) -> noko_tool_kit::graphql::ResolverFuture<'_> {
        Box::pin(async move {
            let name = arguments
                .get("name")
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| noko_tool_kit::graphql::runtime::ResolverError {
                    message: "settings name is required".into(),
                    published: true,
                })?;
            resource_lookup(
                name,
                &self.token,
                &self.cancel,
                "accounts/{account}/dataSharingSettings",
            )
            .await
            .map_err(|message| noko_tool_kit::graphql::runtime::ResolverError {
                message: message.into(),
                published: true,
            })
        })
    }
}
