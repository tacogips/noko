use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, StatusCode};
use http_body_util::BodyExt;
use noko_graphql::console::InstanceDefinition;
use noko_server::{
    AdditionalRequest, AdditionalRoutes, GateConfig, admit,
    console::{ConsoleHost, HostConsoleSnapshot, HostInstanceMetadata, SourceKind},
    overview::OverviewRoutes,
    serving_admission::{ControllerError, ServingController},
};
use std::collections::BTreeMap;
use tokio_util::sync::CancellationToken;

async fn response(routes: &OverviewRoutes) -> (StatusCode, String) {
    let mut headers = HeaderMap::new();
    headers.insert("host", HeaderValue::from_static("localhost"));
    let config = GateConfig {
        authority: "localhost",
        origin: "http://localhost",
        csrf_token: b"token",
    };
    let admission = admit(&config, &Method::GET, "/overview", &headers, 0).unwrap();
    let request = AdditionalRequest {
        admission,
        headers: &headers,
        body: Bytes::new(),
        peer: "127.0.0.1:1234".parse().unwrap(),
        cancelled: CancellationToken::new(),
    };
    let response = routes.handle(request).await.unwrap();
    let status = response.status();
    let body = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8(body.to_vec()).unwrap())
}
#[tokio::test]
async fn overview_is_actual_status_and_unconfigured_is_unavailable() {
    let host = ConsoleHost::default();
    let routes = OverviewRoutes::new(host.clone(), None);
    assert_eq!(
        response(&routes).await,
        (
            StatusCode::SERVICE_UNAVAILABLE,
            "{\"error\":\"unavailable\",\"serviceName\":\"noko\"}".into()
        )
    );
    let controller = ServingController::default();
    controller.bind_instance("one").unwrap();
    controller
        .reload(|_, _| async { Ok::<_, ControllerError>(()) })
        .await
        .unwrap();
    let instance: InstanceDefinition = serde_json::from_value(serde_json::json!({"identity":"one","workflowId":"w","configuration":{"workingDirectory":"/private/path"}})).unwrap();
    host.publish(HostConsoleSnapshot {
        profile: "local".into(),
        revision: 1,
        instances: vec![instance],
        controllers: BTreeMap::from([("one".into(), controller)]),
        metadata: BTreeMap::from([(
            "one".into(),
            HostInstanceMetadata {
                source_kind: SourceKind::Directory,
                is_default: false,
                enabled_at_launch: true,
            },
        )]),
        overview: None,
    })
    .unwrap();
    assert_eq!(
        response(&routes).await,
        (
            StatusCode::OK,
            "{\"activeInstances\":1,\"instances\":1,\"serviceName\":\"noko\"}".into()
        )
    );
}
