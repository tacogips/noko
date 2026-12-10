//! Tag Manager read methods with action suffixes and optional filters.
use bytes::Bytes;
use http::{
    Request,
    header::{AUTHORIZATION, HeaderValue},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_ganalytics_core::{resources::matches_resource_pattern, secret::SecretValue};
use noko_tool_kit::{
    catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value};
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

const SPECIALS: &[(&str, &str, &str, &str)] = &[
    ("gtmLookupContainer", "", "", "accounts/containers:lookup"),
    (
        "gtmContainerSnippet",
        "path",
        "accounts/{account}/containers/{container}",
        ":snippet",
    ),
    (
        "gtmWorkspaceStatus",
        "path",
        "accounts/{account}/containers/{container}/workspaces/{workspace}",
        "/status",
    ),
    (
        "gtmLatestVersionHeader",
        "parent",
        "accounts/{account}/containers/{container}",
        "/version_headers:latest",
    ),
    (
        "gtmLiveVersion",
        "parent",
        "accounts/{account}/containers/{container}",
        "/versions:live",
    ),
    (
        "gtmVersion",
        "path",
        "accounts/{account}/containers/{container}/versions/{version}",
        "",
    ),
];
/// Add action-shaped reads to the catalog.
pub fn add_catalog(catalog: &mut Catalog) {
    for (field, argument, _, _) in SPECIALS {
        let mut args = if argument.is_empty() {
            ["tagId", "destinationId"]
                .into_iter()
                .map(|name| ArgDef {
                    name: name.into(),
                    description: None,
                    ty: TypeRef::Named("String".into()),
                    default_value: None,
                })
                .collect()
        } else {
            vec![ArgDef {
                name: (*argument).into(),
                description: None,
                ty: TypeRef::NonNull(Box::new(TypeRef::Named("String".into()))),
                default_value: None,
            }]
        };
        if *field == "gtmVersion" {
            args.push(ArgDef {
                name: "containerVersionId".into(),
                description: None,
                ty: TypeRef::Named("String".into()),
                default_value: None,
            });
        }
        catalog.operations.push(Operation {
            name: (*field).into(),
            kind: OperationKind::Query,
            description: None,
            args,
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
}
/// Build an action-shaped GET request on the fixed Tag Manager host.
pub fn request(
    field: &str,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    let (_, argument, pattern, suffix) = SPECIALS
        .iter()
        .find(|(name, _, _, _)| *name == field)
        .ok_or("unsupported operation")?;
    let mut url = if field == "gtmLookupContainer" {
        let mut url = url::Url::parse(
            "https://tagmanager.googleapis.com/tagmanager/v2/accounts/containers:lookup",
        )
        .map_err(|_| "invalid endpoint")?;
        for key in ["tagId", "destinationId"] {
            if let Some(value) = args.get(key).filter(|v| !v.is_null()) {
                url.query_pairs_mut()
                    .append_pair(key, value.as_str().ok_or("invalid identifier")?);
            }
        }
        url
    } else {
        let resource = args
            .get(*argument)
            .and_then(Value::as_str)
            .ok_or("resource name is required")?;
        if !matches_resource_pattern(resource, &[pattern]) {
            return Err("invalid resource name");
        }
        url::Url::parse(&format!(
            "https://tagmanager.googleapis.com/tagmanager/v2/{resource}{suffix}"
        ))
        .map_err(|_| "invalid endpoint")?
    };
    if field == "gtmVersion"
        && let Some(value) = args.get("containerVersionId").filter(|v| !v.is_null())
    {
        url.query_pairs_mut().append_pair(
            "containerVersionId",
            value.as_str().ok_or("invalid container version id")?,
        );
    }
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    auth.set_sensitive(true);
    Request::get(url.as_str())
        .header(AUTHORIZATION, auth)
        .body(Bytes::new())
        .map_err(|_| "invalid request")
}
struct SpecialResolver {
    field: &'static str,
    token: SecretValue,
    cancel: CancellationToken,
}
impl Resolver for SpecialResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let request = request(self.field, &args, &self.token).map_err(published)?;
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                timeout: Some(Duration::from_secs(30)),
                ..ClientOptions::default()
            });
            let response = client
                .execute(request, &self.cancel)
                .await
                .map_err(|_| published("request failed"))?;
            if !response.status().is_success() {
                return Err(published("request was rejected"));
            }
            let body = read_body(response, 8 * 1024 * 1024)
                .await
                .map_err(|_| published("response could not be read"))?;
            serde_json::from_slice(&body).map_err(|_| published("response was invalid JSON"))
        })
    }
}
fn published(message: &'static str) -> ResolverError {
    ResolverError {
        message: message.into(),
        published: true,
    }
}
/// Register action-shaped read resolvers.
pub fn register(resolvers: &mut ResolverMap, token: SecretValue, cancel: CancellationToken) {
    for (field, _, _, _) in SPECIALS {
        resolvers.insert(
            (OperationKind::Query, (*field).into()),
            Arc::new(SpecialResolver {
                field,
                token: token.clone(),
                cancel: cancel.clone(),
            }),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path},
    };
    #[tokio::test]
    async fn lookup_encodes_optional_identifier() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/tagmanager/v2/accounts/containers:lookup"))
            .and(wiremock::matchers::query_param("tagId", "G-TEST+1"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
            .expect(1)
            .mount(&server)
            .await;
        let token = SecretValue::new("synthetic-token".into());
        let args = json!({"tagId":"G-TEST+1"});
        let mut req = request("gtmLookupContainer", args.as_object().unwrap(), &token).unwrap();
        let target = req.uri().path_and_query().unwrap().to_string();
        *req.uri_mut() = format!("{}{}", server.uri(), target).parse().unwrap();
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        });
        assert_eq!(
            client
                .execute(req, &CancellationToken::new())
                .await
                .unwrap()
                .status(),
            200
        );
    }
    #[tokio::test]
    async fn special_actions_use_fixed_resources_and_transport() {
        let server = MockServer::start().await;
        let token = SecretValue::new("synthetic-token".into());
        for (field, argument, pattern, suffix) in SPECIALS {
            if argument.is_empty() {
                continue;
            }
            let resource = pattern
                .split('/')
                .map(|part| if part.starts_with('{') { "123" } else { part })
                .collect::<Vec<_>>()
                .join("/");
            let expected = format!("/tagmanager/v2/{resource}{suffix}");
            Mock::given(method("GET"))
                .and(path(expected.clone()))
                .and(header("authorization", "Bearer synthetic-token"))
                .respond_with(ResponseTemplate::new(200).set_body_json(json!({"name": resource})))
                .mount(&server)
                .await;
            let args = json!({(*argument):resource}).as_object().unwrap().clone();
            let mut request = request(field, &args, &token).unwrap();
            assert_eq!(request.uri().host(), Some("tagmanager.googleapis.com"));
            *request.uri_mut() = format!("{}{}", server.uri(), expected).parse().unwrap();
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            });
            assert_eq!(
                client
                    .execute(request, &CancellationToken::new())
                    .await
                    .unwrap()
                    .status(),
                200
            );
        }
    }
}
