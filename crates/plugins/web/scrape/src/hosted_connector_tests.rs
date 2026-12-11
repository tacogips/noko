//! Hosted origin validation and wire dispatch through an isolated connector.

use super::{Backend, HostedOptions, fetch_hosted_with_connector};
use noko_plugin_web_core::{ssrf::ExecContext, transport};
use url::{Position, Url};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

#[tokio::test]
async fn accepted_hosted_origins_dispatch_through_injected_connector() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1/scrape"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(serde_json::json!({"data":{"html":"fixture"}})),
        )
        .expect(2)
        .mount(&server)
        .await;
    let target = Url::parse("https://target.example.test/").unwrap();
    for origin in ["https://provider.example.test", "http://127.0.0.1:12345"] {
        let base = Url::parse(origin).unwrap();
        let options = HostedOptions {
            backend: Backend::Firecrawl,
            base_url: &base,
            target: &target,
            api_key: "synthetic-token",
            account_id: None,
            render_js: false,
        };
        let output = fetch_hosted_with_connector(
            &options,
            ExecContext::StandaloneCli {
                allow_private: false,
            },
            false,
            4096,
            async |endpoint, request, limit| {
                assert_eq!(endpoint.origin(), base.origin());
                let fixture = Url::parse(&format!(
                    "{}{}",
                    server.uri(),
                    &endpoint[Position::BeforePath..Position::AfterQuery]
                ))
                .unwrap();
                transport::send_standalone(
                    &fixture,
                    request,
                    limit,
                    ExecContext::StandaloneCli {
                        allow_private: true,
                    },
                    true,
                )
                .await
            },
        )
        .await
        .unwrap();
        assert_eq!(output, "fixture");
    }
    server.verify().await;
}
