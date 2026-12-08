#![forbid(unsafe_code)]

use noko_plugin_resend_core::transport::Network;

/// Execute commands permitted by this tier.
pub async fn run(
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
) -> noko_plugin_resend_cli::Output {
    run_on(Network::Public, args, env).await
}

async fn run_on(
    network: Network,
    args: &[String],
    env: &std::collections::BTreeMap<String, String>,
) -> noko_plugin_resend_cli::Output {
    let operations = noko_plugin_resend_read::operations()
        .into_iter()
        .map(|op| noko_plugin_resend_cli::Operation {
            name: op.name,
            method: op.method,
            path: op.path,
        })
        .collect::<Vec<_>>();
    noko_plugin_resend_cli::run_on(network, args, env, &operations, None).await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn commands_list_tier_and_doctor_is_secret_free() {
        let env = std::collections::BTreeMap::from([(
            "RESEND_API_KEY".to_owned(),
            "re_offline_fixture_reader_key".to_owned(),
        )]);
        let result = run(&["commands".into()], &env).await;
        assert_eq!(result.code, 0);
        assert_eq!(result.stdout.lines().count(), 43);
        let result = run(&["doctor".into()], &env).await;
        assert_eq!(result.code, 0);
        assert!(!result.stdout.contains("re_offline_fixture_reader_key"));
        assert!(!result.stderr.contains("re_offline_fixture_reader_key"));
    }

    #[tokio::test]
    async fn reader_rejects_write_and_scopes_contact_list() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{header, method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/segments/fixture-segment/contacts"))
            .and(header(
                "authorization",
                "Bearer re_offline_fixture_reader_key",
            ))
            .respond_with(ResponseTemplate::new(200).set_body_raw(
                r#"{"object":"list","has_more":false,"data":[]}"#,
                "application/json",
            ))
            .expect(1)
            .mount(&server)
            .await;
        let env = std::collections::BTreeMap::from([
            ("RESEND_BASE_URL".into(), server.uri()),
            (
                "RESEND_API_KEY".into(),
                "re_offline_fixture_reader_key".into(),
            ),
        ]);
        let response = run_on(
            Network::LoopbackFixture,
            &[
                "contacts".into(),
                "list".into(),
                "--segment".into(),
                "fixture-segment".into(),
            ],
            &env,
        )
        .await;
        assert_eq!(response.code, 0);
        let denied = run_on(
            Network::LoopbackFixture,
            &["emails".into(), "send".into()],
            &env,
        )
        .await;
        assert_ne!(denied.code, 0);
    }
}
