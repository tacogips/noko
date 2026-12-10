//! Collection reads with bounded, opaque pagination.
use crate::list_specs::LISTS;
use bytes::Bytes;
use http::{
    Request,
    header::{AUTHORIZATION, HeaderValue},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_ganalytics_core::{resources::matches_resource_pattern, secret::SecretValue};
use noko_tool_kit::{
    catalog::{ArgDef, Catalog, NamedType, NamedTypeKind, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value, json};
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

/// Add supported collection reads to the reader catalog.
pub fn add_list_catalog(catalog: &mut Catalog) {
    catalog.types.push(NamedType {
        name: "PageInput".into(),
        description: None,
        kind: NamedTypeKind::InputObject {
            input_fields: vec![
                ArgDef {
                    name: "pageSize".into(),
                    description: None,
                    ty: TypeRef::Named("Int".into()),
                    default_value: None,
                },
                ArgDef {
                    name: "nextPageToken".into(),
                    description: None,
                    ty: TypeRef::Named("String".into()),
                    default_value: None,
                },
            ],
        },
    });
    catalog.types.push(NamedType {
        name: "GtmPageInput".into(),
        description: None,
        kind: NamedTypeKind::InputObject {
            input_fields: vec![ArgDef {
                name: "nextPageToken".into(),
                description: None,
                ty: TypeRef::Named("String".into()),
                default_value: None,
            }],
        },
    });
    for (field, _, pattern, _, _) in LISTS {
        let mut args = Vec::new();
        if !pattern.is_empty() {
            args.push(ArgDef {
                name: "parent".into(),
                description: None,
                ty: TypeRef::NonNull(Box::new(TypeRef::Named("String".into()))),
                default_value: None,
            });
        }
        if *field != "gtmDestinations" {
            args.push(ArgDef {
                name: "page".into(),
                description: None,
                ty: TypeRef::Named(
                    if field.starts_with("gtm") {
                        "GtmPageInput"
                    } else {
                        "PageInput"
                    }
                    .into(),
                ),
                default_value: None,
            });
        }
        let extra = match *field {
            "gaProperties" => Some(("filter", "String", true)),
            "gaReportingDataAnnotations" => Some(("filter", "String", false)),
            "gaAccounts" => Some(("showDeleted", "Boolean", false)),
            "gtmAccounts" => Some(("includeGoogleTags", "Boolean", false)),
            "gtmVersionHeaders" => Some(("includeDeleted", "Boolean", false)),
            _ => None,
        };
        if let Some((name, kind, required)) = extra {
            let ty = TypeRef::Named(kind.into());
            args.push(ArgDef {
                name: name.into(),
                description: None,
                ty: if required {
                    TypeRef::NonNull(Box::new(ty))
                } else {
                    ty
                },
                default_value: None,
            });
        }
        if *field == "gaProperties" {
            args.push(ArgDef {
                name: "showDeleted".into(),
                description: None,
                ty: TypeRef::Named("Boolean".into()),
                default_value: None,
            });
        }
        catalog.operations.push(Operation {
            name: (*field).into(),
            kind: OperationKind::Query,
            description: None,
            args,
            result_type: Some(TypeRef::Named(
                if *field == "gaAccounts" {
                    "GAAccountConnection"
                } else {
                    "JSON"
                }
                .into(),
            )),
        });
    }
}
/// Construct a fixed-host collection request.
pub fn list_request(
    field: &str,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    let (_, service, pattern, collection, _) = LISTS
        .iter()
        .find(|(name, _, _, _, _)| *name == field)
        .ok_or("unsupported operation")?;
    let parent = if pattern.is_empty() {
        ""
    } else {
        let value = args
            .get("parent")
            .and_then(Value::as_str)
            .ok_or("parent is required")?;
        if !matches_resource_pattern(value, &[pattern]) {
            return Err("invalid parent resource name");
        }
        value
    };
    let middle = if parent.is_empty() {
        String::new()
    } else {
        format!("{parent}/")
    };
    let mut url = url::Url::parse(&format!(
        "https://{}{}/{}{}",
        service.host(),
        service.path_prefix(),
        middle,
        collection
    ))
    .map_err(|_| "invalid collection endpoint")?;
    if field == "gaProperties" && !args.get("filter").is_some_and(Value::is_string) {
        return Err("filter is required");
    }
    for key in [
        "filter",
        "showDeleted",
        "includeGoogleTags",
        "includeDeleted",
    ] {
        if let Some(value) = args.get(key).filter(|v| !v.is_null()) {
            let value = if key == "filter" {
                value.as_str().ok_or("invalid filter")?.to_owned()
            } else {
                value.as_bool().ok_or("invalid boolean filter")?.to_string()
            };
            url.query_pairs_mut().append_pair(key, &value);
        }
    }
    if let Some(page) = args.get("page").filter(|v| !v.is_null()) {
        let page = page.as_object().ok_or("page must be an object")?;
        if page
            .keys()
            .any(|key| key != "pageSize" && key != "nextPageToken")
        {
            return Err("invalid page field");
        }
        if field.starts_with("gtm") && page.contains_key("pageSize") {
            return Err("invalid page field");
        }
        if let Some(size) = page.get("pageSize").filter(|v| !v.is_null()) {
            let max = if field == "gaMeasurementProtocolSecrets" {
                10
            } else if service.host() == "analyticsdata.googleapis.com" {
                1000
            } else {
                200
            };
            let size = size
                .as_u64()
                .filter(|size| *size > 0 && *size <= max)
                .ok_or("invalid page size")?;
            url.query_pairs_mut()
                .append_pair("pageSize", &size.to_string());
        }
        if let Some(cursor) = page.get("nextPageToken").filter(|v| !v.is_null()) {
            let cursor = cursor.as_str().ok_or("invalid page token")?;
            url.query_pairs_mut().append_pair("pageToken", cursor);
        }
    }
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    auth.set_sensitive(true);
    Request::get(url.as_str())
        .header(AUTHORIZATION, auth)
        .body(Bytes::new())
        .map_err(|_| "invalid collection request")
}
struct ListResolver {
    field: &'static str,
    token: SecretValue,
    cancel: CancellationToken,
    #[cfg(test)]
    test_base: Option<String>,
}
impl Resolver for ListResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let request = list_request(self.field, &args, &self.token).map_err(published)?;
            #[cfg(test)]
            let request = if let Some(base) = &self.test_base {
                let mut request = request;
                let target = request
                    .uri()
                    .path_and_query()
                    .ok_or_else(|| published("invalid collection endpoint"))?
                    .as_str();
                *request.uri_mut() = format!("{base}{target}")
                    .parse()
                    .map_err(|_| published("invalid collection endpoint"))?;
                request
            } else {
                request
            };
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                timeout: Some(Duration::from_secs(30)),
                ..ClientOptions::default()
            });
            let response = client
                .execute(request, &self.cancel)
                .await
                .map_err(|_| published("collection request failed"))?;
            if !response.status().is_success() {
                return Err(published("collection request was rejected"));
            }
            let body = read_body(response, 8 * 1024 * 1024)
                .await
                .map_err(|_| published("collection response could not be read"))?;
            let value: Value = serde_json::from_slice(&body)
                .map_err(|_| published("collection response was invalid JSON"))?;
            let (_, _, _, _, key) = LISTS
                .iter()
                .find(|(field, _, _, _, _)| *field == self.field)
                .ok_or_else(|| published("unsupported operation"))?;
            if self.field == "gtmDestinations" {
                return Ok(value.get(key).cloned().unwrap_or_else(|| json!([])));
            }
            Ok(
                json!({"nodes": value.get(key).cloned().unwrap_or_else(|| json!([])), "pageInfo": {"nextPageToken": value.get("nextPageToken").cloned().unwrap_or(Value::Null)}}),
            )
        })
    }
}
fn published(message: &'static str) -> ResolverError {
    ResolverError {
        message: message.into(),
        published: true,
    }
}
/// Register collection resolvers.
pub fn register_list_resolvers(
    resolvers: &mut ResolverMap,
    token: SecretValue,
    cancel: CancellationToken,
) {
    for (field, _, _, _, _) in LISTS {
        resolvers.insert(
            (OperationKind::Query, (*field).into()),
            Arc::new(ListResolver {
                field,
                token: token.clone(),
                cancel: cancel.clone(),
                #[cfg(test)]
                test_base: None,
            }),
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path, query_param},
    };
    #[tokio::test]
    async fn all_collection_routes_encode_pagination_and_reject_bad_parents() {
        let server = MockServer::start().await;
        let token = SecretValue::new("synthetic-token".into());
        for (field, service, pattern, collection, key) in LISTS {
            if pattern.is_empty() || *field == "gtmDestinations" {
                continue;
            }
            let parent = pattern
                .split('/')
                .map(|part| if part.starts_with('{') { "123" } else { part })
                .collect::<Vec<_>>()
                .join("/");
            let expected = format!("{}/{}/{}", service.path_prefix(), parent, collection);
            Mock::given(method("GET"))
                .and(path(expected.clone()))
                .and(header("authorization", "Bearer synthetic-token"))
                .and(query_param("pageToken", "a+/="))
                .respond_with(
                    ResponseTemplate::new(200).set_body_json(
                        json!({(*key): [{"name":"synthetic"}], "nextPageToken":"next"}),
                    ),
                )
                .mount(&server)
                .await;
            let page = if field.starts_with("gtm") {
                json!({"nextPageToken": "a+/="})
            } else {
                json!({"pageSize": 1, "nextPageToken": "a+/="})
            };
            let args = json!({"parent": parent, "page": page})
                .as_object()
                .unwrap()
                .clone();
            let mut request = list_request(field, &args, &token).unwrap();
            assert_eq!(request.uri().host(), Some(service.host()));
            let path_query = request.uri().path_and_query().unwrap().as_str().to_owned();
            *request.uri_mut() = format!("{}{}", server.uri(), path_query).parse().unwrap();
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
                serde_json::from_slice::<Value>(&body).unwrap()[*key][0]["name"],
                "synthetic"
            );
            let invalid = json!({"parent": "properties/../accounts/1"})
                .as_object()
                .unwrap()
                .clone();
            assert!(list_request(field, &invalid, &token).is_err());
        }
    }
}

#[cfg(test)]
mod root_tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    #[tokio::test]
    async fn root_collections_preserve_filters_and_loopback_targets() {
        let server = MockServer::start().await;
        let token = SecretValue::new("synthetic-token".into());
        for (field, route, args) in [
            ("gaAccountSummaries", "/v1beta/accountSummaries", json!({})),
            (
                "gaAccounts",
                "/v1beta/accounts",
                json!({"showDeleted":true}),
            ),
            (
                "gaProperties",
                "/v1beta/properties",
                json!({"filter":"parent:accounts/123"}),
            ),
            (
                "gtmAccounts",
                "/tagmanager/v2/accounts",
                json!({"includeGoogleTags":true}),
            ),
        ] {
            Mock::given(method("GET"))
                .and(path(route))
                .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
                .mount(&server)
                .await;
            let mut request = list_request(field, args.as_object().unwrap(), &token).unwrap();
            let target = request.uri().path_and_query().unwrap().to_string();
            *request.uri_mut() = format!("{}{}", server.uri(), target).parse().unwrap();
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

#[cfg(test)]
mod resolver_tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path, query_param},
    };

    #[test]
    fn gtm_catalog_and_requests_only_accept_page_token() {
        let mut catalog = crate::catalog::account_catalog();
        add_list_catalog(&mut catalog);
        let page = catalog
            .types
            .iter()
            .find(|ty| ty.name == "GtmPageInput")
            .unwrap();
        let NamedTypeKind::InputObject { input_fields } = &page.kind else {
            panic!("expected input object")
        };
        assert_eq!(
            input_fields
                .iter()
                .map(|field| field.name.as_str())
                .collect::<Vec<_>>(),
            vec!["nextPageToken"]
        );
        let token = SecretValue::new("synthetic-token".into());
        for (field, _, pattern, _, _) in LISTS
            .iter()
            .filter(|(field, _, _, _, _)| field.starts_with("gtm") && *field != "gtmDestinations")
        {
            let operation = catalog
                .operations
                .iter()
                .find(|op| op.name == *field)
                .unwrap();
            assert!(
                operation.args.iter().any(
                    |arg| arg.name == "page" && arg.ty == TypeRef::Named("GtmPageInput".into())
                )
            );
            let parent = pattern
                .split('/')
                .map(|part| if part.starts_with('{') { "123" } else { part })
                .collect::<Vec<_>>()
                .join("/");
            let args = json!({"parent": parent, "page": {"pageSize": 1}});
            assert!(list_request(field, args.as_object().unwrap(), &token).is_err());
            let args = json!({"parent": parent, "page": {"nextPageToken": "a+/="}});
            let request = list_request(field, args.as_object().unwrap(), &token).unwrap();
            let url = url::Url::parse(&request.uri().to_string()).unwrap();
            assert_eq!(
                url.query_pairs().collect::<Vec<_>>(),
                vec![("pageToken".into(), "a+/=".into())]
            );
        }
    }

    #[tokio::test]
    async fn collection_resolver_shapes_connections_and_destinations() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v1beta/accounts"))
            .and(query_param("pageToken", "cursor"))
            .respond_with(ResponseTemplate::new(200).set_body_json(
                json!({"accounts": [{"name": "accounts/1"}], "nextPageToken": "next"}),
            ))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/tagmanager/v2/accounts/1/containers/2/destinations"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"destination": [{"name": "one"}]})),
            )
            .expect(1)
            .mount(&server)
            .await;
        for (field, args, expected) in [
            (
                "gaAccounts",
                json!({"page": {"nextPageToken":"cursor"}}),
                json!({"nodes": [{"name": "accounts/1"}], "pageInfo": {"nextPageToken": "next"}}),
            ),
            (
                "gtmDestinations",
                json!({"parent": "accounts/1/containers/2"}),
                json!([{"name":"one"}]),
            ),
        ] {
            let resolver = ListResolver {
                field,
                token: SecretValue::new("synthetic-token".into()),
                cancel: CancellationToken::new(),
                test_base: Some(server.uri()),
            };
            assert_eq!(
                resolver
                    .resolve(args.as_object().unwrap().clone())
                    .await
                    .unwrap(),
                expected
            );
        }
    }
}
