use super::*;
use noko_modelcatalog::{
    DecisionEngine, EnvVarName, ExecutionBackend, ProviderId, ProviderInstance, ProviderKind,
};
use std::time::Duration;

struct SyntheticKinko;

impl noko_procrun::ProcessRunner for SyntheticKinko {
    fn run<'a>(
        &'a self,
        _: noko_procrun::CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async {
            Ok(noko_procrun::RunResult {
                stdout: b"synthetic-key".to_vec(),
                ..Default::default()
            })
        })
    }
}

#[tokio::test]
async fn loopback_override_is_confined_to_openrouter_decisions_grant() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let app_root = root.join("app");
    std::fs::create_dir(&home).unwrap();
    std::fs::create_dir(&app_root).unwrap();
    let env = noko_sandbox::EnvMap::from([
        ("NOKO_PARITY_MODE".into(), "1".into()),
        (
            "NOKO_PARITY_OPENROUTER_BASE_URL".into(),
            "http://127.0.0.1:4321/api".into(),
        ),
    ]);
    let override_values = crate::composition::env::parity_overrides(&env).unwrap();
    let provider = ProviderInstance {
        label: None,
        id: ProviderId::parse("fixture").unwrap(),
        driver: ExecutionBackend::OpenRouter,
        kind: ProviderKind::DecisionEngine {
            engine: DecisionEngine::OpenRouterDecisions,
            question_kinds: vec!["Noul".into()],
            api_key_env: EnvVarName::parse("TEST_OPENROUTER_KEY").unwrap(),
        },
        env: vec![],
        custom_models: vec![],
    };
    let kinko = noko_kinko::KinkoClient::new("/synthetic/kinko".into(), Arc::new(SyntheticKinko));
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(&root, "");
    for (overrides, expected) in [(Default::default(), false), (override_values, true)] {
        let ctx = Composition::from_parts(
            overrides,
            env.clone(),
            home.clone(),
            root.clone(),
            app_root.clone(),
            root.join("noko"),
        );
        let grant = crate::composition::grants::openrouter_decisions_grant(
            &provider,
            &kinko,
            1,
            Duration::from_secs(1),
            tokio_util::sync::CancellationToken::new(),
            &ctx.parity_overrides,
        )
        .await
        .unwrap();
        let workflow_id = noko_workflow::model::WorkflowId::new("fixture").unwrap();
        let grants = [(
            ("origin".into(), workflow_id.clone()),
            execution::WorkflowGrants {
                openrouter_decisions: Some(grant),
                ..Default::default()
            },
        )]
        .into();
        let store = LocalSessionStore::open(&ctx).unwrap();
        let ports = make_ports(
            &ctx,
            &root,
            &store,
            &PluginInvocationRegistry::new(),
            Arc::new(noko_clock::SystemClock),
            grants,
        )
        .unwrap();
        assert!(!ports.sdk_allow_loopback_http);
        let grant = &ports.grants[&("origin".into(), workflow_id)];
        assert_eq!(
            grant
                .openrouter_decisions
                .as_ref()
                .unwrap()
                .allow_loopback_http,
            expected
        );
    }
}
