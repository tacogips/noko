use std::time::Duration;

use bytes::Bytes;
use http::Request;
use noko_httpx::{ClientOptions, HttpxClient, RedirectPolicy};
use noko_plugin_ganalytics_core::{
    secret::SecretValue,
    tiers::{Tier, WRITER_MUTATIONS, known_tier},
};
use noko_plugin_ganalytics_write::{
    capabilities::{MUTATIONS, MutationSpec},
    dispatch_mutation, mutation_request,
};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, method, path, query_param},
};

fn spec(field: &str) -> &'static MutationSpec {
    MUTATIONS
        .iter()
        .find(|spec| spec.field == field)
        .expect("writer mutation")
}

fn args(entries: &[(&str, Value)]) -> Map<String, Value> {
    entries
        .iter()
        .map(|(key, value)| ((*key).into(), value.clone()))
        .collect()
}

fn request(field: &str, arguments: Map<String, Value>) -> Result<Request<Bytes>, &'static str> {
    mutation_request(
        spec(field),
        &arguments,
        &SecretValue::new("synthetic-token".into()),
    )
}

fn mock_request(mut request: Request<Bytes>, server: &MockServer) -> Request<Bytes> {
    let target = request.uri().path_and_query().expect("request target");
    *request.uri_mut() = format!("{}{target}", server.uri())
        .parse()
        .expect("mock URL");
    request
}

fn client() -> HttpxClient {
    HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        timeout: Some(Duration::from_secs(10)),
        ..ClientOptions::default()
    })
}

#[test]
fn mutation_table_is_exactly_the_writer_tier() {
    let mut actual: Vec<_> = MUTATIONS.iter().map(|spec| spec.field).collect();
    let mut expected = WRITER_MUTATIONS.to_vec();
    actual.sort_unstable();
    expected.sort_unstable();
    assert_eq!(actual, expected);
    assert!(
        actual
            .iter()
            .all(|field| known_tier(field, true) == Some(Tier::Writer))
    );
}

#[tokio::test]
async fn representative_mutations_send_once_with_expected_requests() {
    let server = MockServer::start().await;
    let body = json!({"displayName":"Synthetic"});
    let cases = [
        (
            "gaCreateAudience",
            "POST",
            "/v1alpha/properties/123/audiences",
            args(&[("parent", json!("properties/123")), ("body", body.clone())]),
        ),
        (
            "gaUpdateAccount",
            "PATCH",
            "/v1beta/accounts/123",
            args(&[
                ("name", json!("accounts/123")),
                ("body", body.clone()),
                ("updateMask", json!("displayName")),
            ]),
        ),
        (
            "gaArchiveAudience",
            "POST",
            "/v1alpha/properties/123/audiences/456:archive",
            args(&[("name", json!("properties/123/audiences/456"))]),
        ),
        (
            "gaCreateDisplayVideo360AdvertiserLinkProposal",
            "POST",
            "/v1alpha/properties/123/displayVideo360AdvertiserLinkProposals",
            args(&[("parent", json!("properties/123")), ("body", body.clone())]),
        ),
        (
            "gtmCreateTransformation",
            "POST",
            "/tagmanager/v2/accounts/123/containers/456/workspaces/789/transformations",
            args(&[
                (
                    "parent",
                    json!("accounts/123/containers/456/workspaces/789"),
                ),
                ("body", body.clone()),
            ]),
        ),
        (
            "gtmUpdateTransformation",
            "PUT",
            "/tagmanager/v2/accounts/123/containers/456/workspaces/789/transformations/10",
            args(&[
                (
                    "name",
                    json!("accounts/123/containers/456/workspaces/789/transformations/10"),
                ),
                ("body", body.clone()),
            ]),
        ),
        (
            "gtmCreateTag",
            "POST",
            "/tagmanager/v2/accounts/123/containers/456/workspaces/789/tags",
            args(&[
                (
                    "parent",
                    json!("accounts/123/containers/456/workspaces/789"),
                ),
                ("body", body.clone()),
            ]),
        ),
    ];
    for (field, verb, target, arguments) in cases {
        let mut mock = Mock::given(method(verb)).and(path(target));
        if field != "gaArchiveAudience" {
            mock = mock.and(body_json(body.clone()));
        }
        if field == "gaUpdateAccount" {
            mock = mock.and(query_param("updateMask", "displayName"));
        }
        mock.respond_with(ResponseTemplate::new(200).set_body_json(json!({"name":"synthetic"})))
            .expect(1)
            .mount(&server)
            .await;
        let result = dispatch_mutation(
            &client(),
            mock_request(request(field, arguments).unwrap(), &server),
            &CancellationToken::new(),
        )
        .await;
        assert!(result.is_ok(), "{field}: {result:?}");
    }
    assert_eq!(server.received_requests().await.unwrap().len(), 7);
}

#[tokio::test]
async fn invalid_resource_and_unsupported_operations_are_not_dispatched() {
    let server = MockServer::start().await;
    assert!(
        request(
            "gaArchiveAudience",
            args(&[("name", json!("properties/../audiences/123"))])
        )
        .is_err()
    );
    let unsupported = MUTATIONS
        .iter()
        .find(|spec| !spec.supported)
        .expect("unsupported mutation fixture");
    assert!(
        mutation_request(
            unsupported,
            &Map::new(),
            &SecretValue::new("synthetic-token".into())
        )
        .is_err()
    );
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn unavailable_response_has_unknown_outcome_and_no_retry() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(503))
        .expect(1)
        .mount(&server)
        .await;
    let request = request(
        "gaArchiveAudience",
        args(&[("name", json!("properties/123/audiences/456"))]),
    )
    .unwrap();
    let error = dispatch_mutation(
        &client(),
        mock_request(request, &server),
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(error.to_ascii_lowercase().contains("unknown"), "{error}");
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn mutation_redirect_is_refused() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(307)
                .insert_header("Location", format!("{}/redirected", server.uri())),
        )
        .expect(1)
        .mount(&server)
        .await;
    let request = request(
        "gaArchiveAudience",
        args(&[("name", json!("properties/123/audiences/456"))]),
    )
    .unwrap();
    assert!(
        dispatch_mutation(
            &client(),
            mock_request(request, &server),
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[test]
fn supported_specs_render_paths_with_synthetic_resources() {
    for spec in MUTATIONS.iter().filter(|spec| spec.supported) {
        let mut candidates = vec![
            "accounts/123".to_owned(),
            "properties/123".to_owned(),
            "properties/123/dataStreams/456".to_owned(),
            "properties/123/dataStreams/456/enhancedMeasurementSettings".to_owned(),
            "properties/123/dataStreams/456/dataRedactionSettings".to_owned(),
            "properties/123/subpropertySyncConfigs/456".to_owned(),
            "accounts/123/containers/456".to_owned(),
            "accounts/123/containers/456/workspaces/789".to_owned(),
            "accounts/123/containers/456/environments/789".to_owned(),
        ];
        let name = spec
            .field
            .strip_prefix("gaUpdate")
            .or_else(|| spec.field.strip_prefix("gaArchive"))
            .or_else(|| spec.field.strip_prefix("gaApprove"))
            .or_else(|| spec.field.strip_prefix("gaCancel"))
            .or_else(|| spec.field.strip_prefix("gtmUpdate"))
            .or_else(|| spec.field.strip_prefix("gtmRevert"));
        if let Some(name) = name {
            let collection = match name {
                "GtagConfig" => "gtag_config".to_owned(),
                "SKAdNetworkConversionValueSchema" => "sKAdNetworkConversionValueSchema".to_owned(),
                _ => {
                    let mut chars = name.chars();
                    format!(
                        "{}{}s",
                        chars.next().unwrap().to_ascii_lowercase(),
                        chars.as_str()
                    )
                }
            };
            for parent in [
                "properties/123",
                "properties/123/dataStreams/456",
                "accounts/123/containers/456/workspaces/789",
            ] {
                candidates.push(format!("{parent}/{collection}/1"));
            }
        }
        let request = candidates
            .iter()
            .find_map(|target| {
                let arguments = args(&[
                    ("name", json!(target)),
                    ("parent", json!(target)),
                    ("body", json!({"displayName":"Synthetic"})),
                    ("updateMask", json!("displayName")),
                ]);
                mutation_request(
                    spec,
                    &arguments,
                    &SecretValue::new("synthetic-token".into()),
                )
                .ok()
            })
            .unwrap_or_else(|| panic!("{} has no valid resource fixture", spec.field));
        assert!(!request.uri().path().contains('{'), "{}", spec.field);
        assert!(!request.uri().path().contains('}'), "{}", spec.field);
        assert_eq!(request.uri().host(), Some(spec.service.host()));
        let path = request.uri().path();
        let prefix = format!("{}/", spec.service.path_prefix());
        let suffix = path
            .strip_prefix(&prefix)
            .unwrap_or_else(|| panic!("{}: {path}", spec.field));
        assert!(!path.contains("//"), "{}: {path}", spec.field);
        assert!(
            !suffix.contains("/v1alpha/")
                && !suffix.contains("/v1beta/")
                && !suffix.contains("/v2/")
                && !suffix.contains("/tagmanager/"),
            "{}: {path}",
            spec.field
        );
        if let Some(name) = spec
            .field
            .strip_prefix("gaCreate")
            .or_else(|| spec.field.strip_prefix("gtmCreate"))
        {
            let collection = match name {
                "GtagConfig" => "gtag_config".to_owned(),
                "SKAdNetworkConversionValueSchema" => "sKAdNetworkConversionValueSchema".to_owned(),
                "RollupProperty" => "properties:createRollupProperty".to_owned(),
                other => {
                    let mut chars = other.chars();
                    format!(
                        "{}{}s",
                        chars.next().unwrap().to_ascii_lowercase(),
                        chars.as_str()
                    )
                }
            };
            assert!(
                path.ends_with(&format!("/{collection}")),
                "{}: {path}",
                spec.field
            );
        }
    }
}

#[tokio::test]
async fn writer_catalog_preflights_and_executes_json_mutation() {
    use noko_plugin_ganalytics_core::preflight::prepare;
    use noko_plugin_ganalytics_write::writer_catalog;
    use noko_tool_kit::graphql::{Resolver, ResolverFuture, ResolverMap, runtime::Runtime};
    use std::sync::Arc;

    struct EchoBody;
    impl Resolver for EchoBody {
        fn resolve(&self, arguments: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async move { Ok(arguments["body"].clone()) })
        }
    }

    let catalog = writer_catalog();
    assert!(catalog.validate().is_empty());
    let document = "mutation Create($body: JSON!) { gaCreateAudience(parent: \"properties/123\", body: $body) }";
    let variables = args(&[("body", json!({"displayName": "Synthetic", "enabled": true}))]);
    let prepared = prepare(document, variables.clone(), &catalog, Tier::Writer).expect("preflight");
    assert_eq!(prepared.variables(), &variables);
    let mut resolvers = ResolverMap::new();
    for operation in &catalog.operations {
        resolvers.insert(
            (operation.kind, operation.name.clone()),
            Arc::new(EchoBody) as Arc<dyn Resolver>,
        );
    }
    let runtime = Runtime::new(catalog.clone(), catalog, resolvers).expect("runtime");
    let result = runtime.execute(document, &variables).await;
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    assert_eq!(
        result.data,
        Some(json!({"gaCreateAudience": {"displayName": "Synthetic", "enabled": true}}))
    );
}
