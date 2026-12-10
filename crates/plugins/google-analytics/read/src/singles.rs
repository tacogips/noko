//! Fixed resource reads from Analytics Admin and Data APIs.
use crate::single_specs::SINGLES;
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

/// Add single-resource queries to the reader catalog.
pub fn add_single_catalog(catalog: &mut Catalog) {
    for (field, _, _) in SINGLES {
        catalog.operations.push(Operation {
            name: (*field).into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![ArgDef {
                name: if field.starts_with("gtm") {
                    "path"
                } else {
                    "name"
                }
                .into(),
                description: None,
                ty: TypeRef::NonNull(Box::new(TypeRef::Named("String".into()))),
                default_value: None,
            }],
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
}

/// Construct a fixed-host single-resource query.
pub fn single_request(
    field: &str,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    let (_, service, pattern) = SINGLES
        .iter()
        .find(|(name, _, _)| *name == field)
        .ok_or("unsupported operation")?;
    let name = args
        .get(if field.starts_with("gtm") {
            "path"
        } else {
            "name"
        })
        .and_then(Value::as_str)
        .ok_or("resource name is required")?;
    if !matches_resource_pattern(name, &[pattern]) {
        return Err("invalid resource name");
    }
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    auth.set_sensitive(true);
    Request::get(format!(
        "https://{}{}/{}",
        service.host(),
        service.path_prefix(),
        name
    ))
    .header(AUTHORIZATION, auth)
    .body(Bytes::new())
    .map_err(|_| "invalid resource endpoint")
}
struct SingleResolver {
    field: &'static str,
    token: SecretValue,
    cancel: CancellationToken,
}
impl Resolver for SingleResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let request = single_request(self.field, &args, &self.token).map_err(published)?;
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                timeout: Some(Duration::from_secs(30)),
                ..ClientOptions::default()
            });
            let response = client
                .execute(request, &self.cancel)
                .await
                .map_err(|_| published("resource request failed"))?;
            if !response.status().is_success() {
                return Err(published("resource request was rejected"));
            }
            let body = read_body(response, 8 * 1024 * 1024)
                .await
                .map_err(|_| published("resource response could not be read"))?;
            serde_json::from_slice(&body)
                .map_err(|_| published("resource response was invalid JSON"))
        })
    }
}
fn published(message: &'static str) -> ResolverError {
    ResolverError {
        message: message.into(),
        published: true,
    }
}
/// Register all single-resource resolvers.
pub fn register_single_resolvers(
    resolvers: &mut ResolverMap,
    token: SecretValue,
    cancel: CancellationToken,
) {
    for (field, _, _) in SINGLES {
        resolvers.insert(
            (OperationKind::Query, (*field).into()),
            Arc::new(SingleResolver {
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
    async fn fixed_resource_routes_use_the_expected_host_and_loopback_contract() {
        let server = MockServer::start().await;
        let token = SecretValue::new("synthetic-token".into());
        for (field, service, pattern) in SINGLES {
            let name = pattern
                .split('/')
                .map(|part| if part.starts_with('{') { "123" } else { part })
                .collect::<Vec<_>>()
                .join("/");
            let expected = format!("{}/{}", service.path_prefix(), name);
            Mock::given(method("GET"))
                .and(path(expected.clone()))
                .and(header("authorization", "Bearer synthetic-token"))
                .respond_with(ResponseTemplate::new(200).set_body_json(json!({"name": name})))
                .mount(&server)
                .await;
            let args = json!({(if field.starts_with("gtm") { "path" } else { "name" }): name})
                .as_object()
                .unwrap()
                .clone();
            let mut request = single_request(field, &args, &token).unwrap();
            assert_eq!(request.uri().host(), Some(service.host()));
            assert_eq!(request.uri().path(), expected);
            *request.uri_mut() = format!("{}{}", server.uri(), expected).parse().unwrap();
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            });
            let response = client
                .execute(request, &CancellationToken::new())
                .await
                .unwrap();
            assert_eq!(response.status(), 200);
            let body = read_body(response, 4096).await.unwrap();
            assert_eq!(
                serde_json::from_slice::<Value>(&body).unwrap(),
                json!({"name": name})
            );
            let invalid = json!({"name": "properties/../secrets/x"})
                .as_object()
                .unwrap()
                .clone();
            assert!(single_request(field, &invalid, &token).is_err());
        }
    }
}
