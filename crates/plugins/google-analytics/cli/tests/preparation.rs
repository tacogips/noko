use noko_plugin_ganalytics_cli::{Command, FORBIDDEN_FLAGS, prepare_command};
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
