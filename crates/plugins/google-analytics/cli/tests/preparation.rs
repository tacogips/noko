use noko_plugin_ganalytics_cli::{Command, FORBIDDEN_FLAGS, prepare_command};

#[test]
fn flag_shaped_option_values_are_rejected_before_help_or_file_access() {
    for option in ["--variables", "--variables-file"] {
        for value in ["--help", "--other"] {
            let args = ["graphql", "query", "{ viewer { id } }", option, value]
                .into_iter()
                .map(str::to_owned)
                .collect::<Vec<_>>();
            assert!(prepare_command(&args, &catalog(), Tier::Reader).is_err());
        }
    }
}
use noko_plugin_ganalytics_core::tiers::Tier;
use noko_tool_kit::catalog::{Catalog, Operation, OperationKind, TypeRef};

fn catalog() -> Catalog {
    Catalog {
        provider: "analytics".into(),
        tier: "writer".into(),
        types: vec![],
        operations: vec![Operation {
            name: "gaCreateProperty".into(),
            kind: OperationKind::Mutation,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        }],
    }
}

#[test]
fn all_forbidden_flags_reject_before_command_dispatch() {
    for flag in FORBIDDEN_FLAGS {
        let args = vec!["--help".to_owned(), format!("{flag}=value")];
        assert!(prepare_command(&args, &catalog(), Tier::Reader).is_err());
    }
}

#[test]
fn file_query_is_read_once_and_tier_checked_locally() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("query.graphql");
    std::fs::write(&path, "mutation { gaCreateProperty }").unwrap();
    let args = vec![
        "graphql".into(),
        "query-file".into(),
        path.to_string_lossy().into_owned(),
    ];
    assert!(prepare_command(&args, &catalog(), Tier::Reader).is_err());
    let command = prepare_command(&args, &catalog(), Tier::Writer).unwrap();
    std::fs::write(path, "invalid query").unwrap();
    match command {
        Command::Query { source, prepared } => {
            assert_eq!(source, "mutation { gaCreateProperty }");
            assert_eq!(prepared.document().fields[0].name, "gaCreateProperty");
        }
        _ => panic!("expected query"),
    }
}

#[tokio::test]
async fn local_errors_precede_credential_lookup() {
    use noko_plugin_ganalytics_cli::run;
    let env = noko_tool_kit::EnvMap::new();
    let args = vec![
        "graphql".into(),
        "query".into(),
        "mutation { gaCreateProperty }".into(),
    ];
    let (status, _) = run(&args, &env, catalog(), Tier::Reader, "1.0", |_| {
        panic!("resolver initialized")
    })
    .await;
    assert_eq!(status, 2);
    let (status, _) = run(
        &["--version".into()],
        &env,
        catalog(),
        Tier::Reader,
        "1.0",
        |_| panic!("resolver initialized"),
    )
    .await;
    assert_eq!(status, 0);
}

struct LoopbackResolver(String);

impl noko_tool_kit::graphql::Resolver for LoopbackResolver {
    fn resolve(
        &self,
        _: serde_json::Map<String, serde_json::Value>,
    ) -> noko_tool_kit::graphql::ResolverFuture<'_> {
        use noko_httpx::HttpDoer;
        Box::pin(async move {
            let request = http::Request::post(&self.0)
                .body(bytes::Bytes::new())
                .unwrap();
            let client = noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default());
            client
                .execute(request, &tokio_util::sync::CancellationToken::new())
                .await
                .map_err(|_| noko_tool_kit::graphql::runtime::ResolverError {
                    message: "loopback request failed".into(),
                    published: true,
                })?;
            Ok(serde_json::json!("ok"))
        })
    }
}

#[tokio::test]
async fn empty_grant_denies_operation_before_dispatch() {
    let server = wiremock::MockServer::start().await;
    wiremock::Mock::given(wiremock::matchers::method("POST"))
        .respond_with(wiremock::ResponseTemplate::new(200))
        .mount(&server)
        .await;
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_GOOGLE_ANALYTICS_ACCESS_TOKEN".into(),
        "synthetic-token".into(),
    );
    env.insert("NOKO_GOOGLE_ANALYTICS_GRANTED_SCOPES".into(), String::new());
    let args = vec![
        "graphql".into(),
        "query".into(),
        "mutation { gaCreateProperty }".into(),
    ];
    let make_resolvers = |_: &str| {
        let mut resolvers = noko_tool_kit::graphql::ResolverMap::new();
        resolvers.insert(
            (OperationKind::Mutation, "gaCreateProperty".into()),
            std::sync::Arc::new(LoopbackResolver(server.uri())),
        );
        resolvers
    };
    let (status, message) = noko_plugin_ganalytics_cli::run(
        &args,
        &env,
        catalog(),
        Tier::Writer,
        "1.0",
        make_resolvers,
    )
    .await;
    assert_eq!(status, 3);
    assert!(message.contains("scope"));
    assert!(server.received_requests().await.unwrap().is_empty());

    let scopes = noko_google_auth::product::scopes_for(
        noko_google_auth::product::GoogleProduct::Analytics,
        noko_google_auth::product::GoogleRole::Writer,
        None,
    )
    .unwrap();
    env.insert(
        "NOKO_GOOGLE_ANALYTICS_GRANTED_SCOPES".into(),
        scopes.join(" "),
    );
    let (status, _) = noko_plugin_ganalytics_cli::run(
        &args,
        &env,
        catalog(),
        Tier::Writer,
        "1.0",
        make_resolvers,
    )
    .await;
    assert_eq!(status, 0);
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn local_failure_is_scrubbed_with_configured_credentials() {
    let mut env = noko_tool_kit::EnvMap::new();
    env.insert(
        "NOKO_GOOGLE_ANALYTICS_ACCESS_TOKEN".into(),
        "client-secret".into(),
    );
    let (status, output) = noko_plugin_ganalytics_cli::run(
        &["--client-secret".into()],
        &env,
        catalog(),
        Tier::Reader,
        "1.0",
        |_| panic!("resolver initialized"),
    )
    .await;
    assert_eq!(status, 2);
    assert!(!output.contains("client-secret"));
    assert!(output.contains("[REDACTED]"));
}
