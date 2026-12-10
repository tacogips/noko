//! Read-only Analytics Data report operations.
use std::{sync::Arc, time::Duration};

use bytes::Bytes;
use http::{
    Request,
    header::{AUTHORIZATION, CONTENT_TYPE, HeaderValue},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_ganalytics_core::{
    resources::matches_resource_pattern, secret::SecretValue, service::ApiService,
};
use noko_tool_kit::{
    catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value};
use tokio_util::sync::CancellationToken;

const REPORTS: &[(&str, ApiService, &str, &str, &str)] = &[
    (
        "gaRunReport",
        ApiService::AnalyticsDataV1Beta,
        "property",
        "properties/{property}",
        "runReport",
    ),
    (
        "gaBatchRunReports",
        ApiService::AnalyticsDataV1Beta,
        "property",
        "properties/{property}",
        "batchRunReports",
    ),
    (
        "gaRunPivotReport",
        ApiService::AnalyticsDataV1Beta,
        "property",
        "properties/{property}",
        "runPivotReport",
    ),
    (
        "gaBatchRunPivotReports",
        ApiService::AnalyticsDataV1Beta,
        "property",
        "properties/{property}",
        "batchRunPivotReports",
    ),
    (
        "gaRunRealtimeReport",
        ApiService::AnalyticsDataV1Beta,
        "property",
        "properties/{property}",
        "runRealtimeReport",
    ),
    (
        "gaCheckCompatibility",
        ApiService::AnalyticsDataV1Beta,
        "property",
        "properties/{property}",
        "checkCompatibility",
    ),
    (
        "gaRunFunnelReport",
        ApiService::AnalyticsDataV1Alpha,
        "property",
        "properties/{property}",
        "runFunnelReport",
    ),
    (
        "gaQueryAudienceExport",
        ApiService::AnalyticsDataV1Beta,
        "name",
        "properties/{property}/audienceExports/{id}",
        "query",
    ),
    (
        "gaQueryAudienceList",
        ApiService::AnalyticsDataV1Alpha,
        "name",
        "properties/{property}/audienceLists/{id}",
        "query",
    ),
    (
        "gaQueryReportTask",
        ApiService::AnalyticsDataV1Alpha,
        "name",
        "properties/{property}/reportTasks/{id}",
        "query",
    ),
    (
        "gaRunAccountAccessReport",
        ApiService::AnalyticsAdminV1Beta,
        "entity",
        "accounts/{account}",
        "runAccessReport",
    ),
    (
        "gaRunPropertyAccessReport",
        ApiService::AnalyticsAdminV1Beta,
        "entity",
        "properties/{property}",
        "runAccessReport",
    ),
    (
        "gaSearchChangeHistoryEvents",
        ApiService::AnalyticsAdminV1Beta,
        "account",
        "accounts/{account}",
        "searchChangeHistoryEvents",
    ),
];

fn required(name: &str, ty: &str) -> ArgDef {
    ArgDef {
        name: name.into(),
        description: None,
        ty: TypeRef::NonNull(Box::new(TypeRef::Named(ty.into()))),
        default_value: None,
    }
}

/// Add the Data API report operations to the reader catalog.
pub fn add_report_catalog(catalog: &mut Catalog) {
    for (field, _, argument, _, _) in REPORTS {
        catalog.operations.push(Operation {
            name: (*field).into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![required(argument, "String"), required("request", "JSON")],
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
}

/// Construct a fixed-host Data API report request.
pub fn report_request(
    field: &str,
    args: &Map<String, Value>,
    token: &SecretValue,
) -> Result<Request<Bytes>, &'static str> {
    let (_, service, argument, pattern, action) = REPORTS
        .iter()
        .find(|(name, _, _, _, _)| *name == field)
        .ok_or("unsupported operation")?;
    let property = args
        .get(*argument)
        .and_then(Value::as_str)
        .ok_or("resource name is required")?;
    if !matches_resource_pattern(property, &[pattern]) {
        return Err("invalid resource name");
    }
    let body = args
        .get("request")
        .filter(|value| value.is_object())
        .ok_or("report request must be an object")?;
    let body = serde_json::to_vec(body).map_err(|_| "invalid report request")?;
    let mut auth = HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| "invalid access token")?;
    auth.set_sensitive(true);
    Request::post(format!(
        "https://{}{}/{property}:{action}",
        service.host(),
        service.path_prefix()
    ))
    .header(AUTHORIZATION, auth)
    .header(CONTENT_TYPE, "application/json")
    .body(body.into())
    .map_err(|_| "invalid report endpoint")
}

struct ReportResolver {
    field: &'static str,
    token: SecretValue,
    cancel: CancellationToken,
}
impl Resolver for ReportResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            let request = report_request(self.field, &args, &self.token).map_err(published)?;
            let client = HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                timeout: Some(Duration::from_secs(30)),
                ..ClientOptions::default()
            });
            let response = client
                .execute(request, &self.cancel)
                .await
                .map_err(|_| published("report request failed"))?;
            if !response.status().is_success() {
                return Err(published("report request was rejected"));
            }
            let body = read_body(response, 8 * 1024 * 1024)
                .await
                .map_err(|_| published("report response could not be read"))?;
            serde_json::from_slice(&body).map_err(|_| published("report response was invalid JSON"))
        })
    }
}
fn published(message: &'static str) -> ResolverError {
    ResolverError {
        message: message.into(),
        published: true,
    }
}

/// Register report resolvers on a reader resolver map.
pub fn register_report_resolvers(
    resolvers: &mut ResolverMap,
    token: SecretValue,
    cancel: CancellationToken,
) {
    for (field, _, _, _, _) in REPORTS {
        resolvers.insert(
            (OperationKind::Query, (*field).into()),
            Arc::new(ReportResolver {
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
        matchers::{body_json, header, method, path},
    };
    #[tokio::test]
    async fn every_report_route_sends_validated_resource_and_json() {
        let server = MockServer::start().await;
        let token = SecretValue::new("synthetic-token".into());
        for (field, service, argument, pattern, action) in REPORTS {
            let name = pattern
                .split('/')
                .map(|part| if part.starts_with('{') { "123" } else { part })
                .collect::<Vec<_>>()
                .join("/");
            let expected = format!("{}/{}:{}", service.path_prefix(), name, action);
            Mock::given(method("POST"))
                .and(path(expected.clone()))
                .and(header("authorization", "Bearer synthetic-token"))
                .and(body_json(json!({"test": true})))
                .respond_with(ResponseTemplate::new(200).set_body_json(json!({"result": []})))
                .mount(&server)
                .await;
            let args = json!({(*argument): name, "request": {"test": true}})
                .as_object()
                .unwrap()
                .clone();
            let mut request = report_request(field, &args, &token).unwrap();
            assert_eq!(request.uri().host(), Some(service.host()));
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
        }
    }
}
