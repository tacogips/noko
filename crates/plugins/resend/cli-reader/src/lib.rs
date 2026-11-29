#![forbid(unsafe_code)]

/// Execute commands permitted by this tier.
pub async fn run(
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
    noko_plugin_resend_cli::run(args, env, &operations).await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn commands_list_tier_and_doctor_is_secret_free() {
        let env = std::collections::BTreeMap::from([(
            "RESEND_API_KEY".to_owned(),
            "re_private_sentinel".to_owned(),
        )]);
        let result = run(&["commands".into()], &env).await;
        assert_eq!(result.code, 0);
        assert_eq!(result.stdout.lines().count(), 43);
        let result = run(&["doctor".into()], &env).await;
        assert_eq!(result.code, 0);
        assert!(!result.stdout.contains("re_private_sentinel"));
        assert!(!result.stderr.contains("re_private_sentinel"));
    }

    #[tokio::test]
    async fn reader_rejects_write_and_scopes_contact_list() {
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/segments/seg1/contacts"))
            .respond_with(ResponseTemplate::new(200).set_body_raw("{}", "application/json"))
            .expect(1)
            .mount(&server)
            .await;
        let env = std::collections::BTreeMap::from([
            ("RESEND_BASE_URL".into(), server.uri()),
            ("RESEND_API_KEY".into(), "key".into()),
        ]);
        let response = run(
            &[
                "contacts".into(),
                "list".into(),
                "--segment".into(),
                "seg1".into(),
            ],
            &env,
        )
        .await;
        assert_eq!(response.code, 0);
        let denied = run(&["emails".into(), "send".into()], &env).await;
        assert_ne!(denied.code, 0);
    }
}
