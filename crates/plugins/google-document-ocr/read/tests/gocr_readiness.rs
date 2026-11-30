use std::time::Duration;

use bytes::Bytes;
use http::{
    Method, Request, StatusCode,
    header::{AUTHORIZATION, HeaderValue},
};
use noko_plugin_gocr_core::{
    OcrCapability, OcrTransport, discovery::DiscoveryVersion, expand_path, find_method,
    host_for_location,
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};
use zeroize::Zeroizing;

const METHOD_ID: &str = "documentai.projects.locations.processors.list";

fn processor_list_request(
    origin: &str,
    project: &str,
    location: &str,
    bearer: &str,
) -> Result<Request<Bytes>, &'static str> {
    if !(6..=30).contains(&project.len())
        || !project.as_bytes()[0].is_ascii_lowercase()
        || project.ends_with('-')
        || !project
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
    {
        return Err("invalid Document AI test project");
    }
    let specification = find_method(DiscoveryVersion::V1, METHOD_ID)
        .map_err(|_| "invalid Document AI reader catalog")?
        .ok_or("missing Document AI reader operation")?;
    if specification.http_method != "GET" || specification.capability != OcrCapability::Reader {
        return Err("invalid Document AI reader operation");
    }
    let (paths, query) = specification
        .validate_parameters(&[
            (
                "parent".into(),
                format!("projects/{project}/locations/{location}"),
            ),
            ("pageSize".into(), "1".into()),
            ("fields".into(), "processors(name)".into()),
        ])
        .map_err(|_| "invalid Document AI reader parameters")?;
    let path = expand_path(&specification.path, &paths, location)?;
    let mut url = url::Url::parse(&format!("{origin}/{path}"))
        .map_err(|_| "invalid Document AI reader URL")?;
    url.query_pairs_mut().extend_pairs(query);
    let mut authorization = HeaderValue::from_str(&format!("Bearer {bearer}"))
        .map_err(|_| "invalid Document AI test credential")?;
    authorization.set_sensitive(true);
    Request::builder()
        .method(Method::GET)
        .uri(url.as_str())
        .header(AUTHORIZATION, authorization)
        .body(Bytes::new())
        .map_err(|_| "invalid Document AI reader request")
}

fn processor_page_is_valid(body: &[u8], location: &str) -> bool {
    let Ok(Value::Object(response)) = serde_json::from_slice(body) else {
        return false;
    };
    let Some(processors) = response.get("processors") else {
        return response.is_empty();
    };
    processors.as_array().is_some_and(|items| {
        items.len() <= 1
            && items.iter().all(|item| {
                item.get("name")
                    .and_then(Value::as_str)
                    .is_some_and(|name| {
                        let segments: Vec<_> = name.split('/').collect();
                        matches!(
                            segments.as_slice(),
                            ["projects", project, "locations", region, "processors", id]
                                if !project.is_empty() && *region == location && !id.is_empty()
                        )
                    })
            })
    })
}

#[tokio::test]
async fn processor_list_reader_dispatches_the_bounded_discovery_request() {
    let server = MockServer::start().await;
    let expected_path = "/v1/projects/fixture-project/locations/fixture-region/processors";
    Mock::given(method("GET"))
        .and(path(expected_path))
        .and(query_param("pageSize", "1"))
        .and(query_param("fields", "processors(name)"))
        .and(header("authorization", "Bearer fixture-bearer"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "processors": [{
                "name": "projects/fixture-project/locations/fixture-region/processors/fixture-id"
            }]
        })))
        .expect(1)
        .mount(&server)
        .await;
    let request = processor_list_request(
        &server.uri(),
        "fixture-project",
        "fixture-region",
        "fixture-bearer",
    )
    .unwrap();
    assert!(request.headers()[AUTHORIZATION].is_sensitive());
    let (status, body) = noko_plugin_gocr_read::execute(
        &OcrTransport::default(),
        METHOD_ID,
        request,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(status, StatusCode::OK);
    assert!(processor_page_is_valid(&body, "fixture-region"));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    assert!(requests[0].body.is_empty());
    assert_eq!(
        requests[0].url.query_pairs().count(),
        2,
        "unexpected query parameter"
    );
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_GOCR=1, a dedicated Document AI token, and a test project"]
async fn live_gocr_processor_list_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_GOCR").as_deref() == Ok("1"),
        "live Document AI test requires NOKO_TEST_LIVE_GOCR=1"
    );
    let token = std::env::var("NOKO_TEST_GOCR_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live Document AI test requires NOKO_TEST_GOCR_ACCESS_TOKEN"));
    assert!(
        !token.trim().is_empty(),
        "live Document AI test requires NOKO_TEST_GOCR_ACCESS_TOKEN"
    );
    let project = std::env::var("NOKO_TEST_GOCR_PROJECT_ID")
        .unwrap_or_else(|_| panic!("live Document AI test requires NOKO_TEST_GOCR_PROJECT_ID"));
    let location = "us";
    let host = host_for_location(location).expect("invalid Document AI test location");
    let request = processor_list_request(&format!("https://{host}"), &project, location, &token)
        .unwrap_or_else(|_| panic!("invalid Document AI readiness request"));
    let transport = OcrTransport::default();
    let cancel = CancellationToken::new();
    let Ok(Ok((status, body))) = tokio::time::timeout(
        Duration::from_secs(10),
        noko_plugin_gocr_read::execute(&transport, METHOD_ID, request, &cancel),
    )
    .await
    else {
        panic!("Document AI readiness request failed");
    };
    assert!(
        status.is_success(),
        "Document AI readiness status was not successful"
    );
    assert!(
        processor_page_is_valid(&body, location),
        "Document AI readiness response has an invalid shape"
    );
}
