//! Operator-owned provider grant provisioning.
use noko_server::builtin_execution::openrouter_decisions_binding::OpenRouterDecisionsGrant;
use noko_server::builtin_execution::sdk_worker::{SdkWorkerGrant, safe_acp_launcher};
use noko_server::builtin_execution::typesafe_binding::TypeSafeGrant;
use noko_workflow::model::WorkflowId;
use serde::Deserialize;
use std::{
    path::{Path, PathBuf},
    time::Duration,
};

/// Official TypeSafe API endpoint, owned by the host rather than workflow input.
pub const TYPESAFE_BASE_URL: &str = "https://api.typesafe.ai/v1";

/// Official OpenRouter API root, owned by the host.
pub const OPENROUTER_API_BASE: &str = "https://openrouter.ai/api";

/// Construct a decision grant from a validated catalog provider and kinko secret.
pub async fn typesafe_grant(
    provider: &noko_modelcatalog::ProviderInstance,
    kinko: &noko_kinko::KinkoClient,
    max_items: usize,
    timeout: Duration,
    cancel: tokio_util::sync::CancellationToken,
) -> Option<TypeSafeGrant> {
    use noko_modelcatalog::{DecisionEngine, ExecutionBackend, ProviderKind};
    provider.validate().ok()?;
    let ProviderKind::DecisionEngine {
        engine: DecisionEngine::TypeSafe,
        question_kinds,
        api_key_env,
    } = &provider.kind
    else {
        return None;
    };
    if provider.driver != ExecutionBackend::TypeSafe
        || question_kinds.is_empty()
        || max_items == 0
        || timeout.is_zero()
    {
        return None;
    }
    let credential = kinko.get(api_key_env.as_str(), cancel).await.ok()?;
    if credential.trim().is_empty() {
        return None;
    }
    Some(TypeSafeGrant {
        credential: noko_ai_agents::core::SecretString::new(credential),
        base_url: TYPESAFE_BASE_URL.into(),
        question_kinds: question_kinds.iter().cloned().collect(),
        max_items,
        timeout,
    })
}

/// Construct an OpenRouter decisions grant from a validated provider and kinko secret.
pub async fn openrouter_decisions_grant(
    provider: &noko_modelcatalog::ProviderInstance,
    kinko: &noko_kinko::KinkoClient,
    max_items: usize,
    timeout: Duration,
    cancel: tokio_util::sync::CancellationToken,
    overrides: &noko_ai_agents::parity_overrides::ParityOverrides,
) -> Option<OpenRouterDecisionsGrant> {
    use noko_modelcatalog::{DecisionEngine, ExecutionBackend, ProviderKind};
    provider.validate().ok()?;
    let ProviderKind::DecisionEngine {
        engine: DecisionEngine::OpenRouterDecisions,
        question_kinds,
        api_key_env,
    } = &provider.kind
    else {
        return None;
    };
    if provider.driver != ExecutionBackend::OpenRouter
        || question_kinds.is_empty()
        || max_items == 0
        || timeout.is_zero()
    {
        return None;
    }
    let credential = kinko.get(api_key_env.as_str(), cancel).await.ok()?;
    if credential.trim().is_empty() {
        return None;
    }
    let (allowed_models, extraction_models) = openrouter_model_grants();
    Some(OpenRouterDecisionsGrant {
        credential: noko_ai_agents::core::SecretString::new(credential),
        base_url: overrides
            .openrouter_base_url()
            .map_or_else(|| OPENROUTER_API_BASE.into(), ToString::to_string),
        allow_loopback_http: overrides.openrouter_base_url().is_some(),
        allowed_models,
        question_kinds: question_kinds.iter().cloned().collect(),
        extraction_models,
        max_items,
        timeout,
    })
}

fn openrouter_model_grants() -> (
    std::collections::BTreeSet<String>,
    std::collections::BTreeSet<String>,
) {
    let models: Vec<_> = noko_modelcatalog::manifest_models()
        .into_iter()
        .filter(|model| {
            model.backend == noko_modelcatalog::ExecutionBackend::OpenRouter
                && model
                    .options
                    .get("decision_engine")
                    .is_some_and(|v| v == "openrouter")
        })
        .collect();
    let extraction_models = models
        .iter()
        .filter(|model| {
            model
                .options
                .get("allow_extractions")
                .is_some_and(|value| value == "true")
        })
        .map(|model| model.id.clone())
        .collect();
    (
        models.into_iter().map(|model| model.id).collect(),
        extraction_models,
    )
}

#[derive(Deserialize)]
struct Config {
    providers: Option<Providers>,
}
#[derive(Deserialize)]
struct Providers {
    cursor: Option<Cursor>,
    kiro: Option<Cursor>,
    muse: Option<Cursor>,
    opencode: Option<OpenCode>,
    pi: Option<OpenCode>,
}
#[derive(Deserialize)]
struct Cursor {
    launcher: PathBuf,
    cwd: PathBuf,
}

#[derive(Deserialize)]
struct OpenCode {
    launcher: PathBuf,
    cwd: PathBuf,
    api_key_env: Option<String>,
    #[serde(default)]
    allowed_tool_kinds: std::collections::BTreeSet<String>,
}

/// Load an operator-configured OpenCode grant, resolving an optional credential via kinko.
pub async fn opencode_grant(
    root: &Path,
    workflow: WorkflowId,
    kinko: Option<&noko_kinko::KinkoClient>,
) -> Option<SdkWorkerGrant> {
    let config: Config =
        toml::from_str(&std::fs::read_to_string(root.join("config.toml")).ok()?).ok()?;
    let opencode = config.providers?.opencode?;
    if !opencode.launcher.is_absolute()
        || !opencode.cwd.is_absolute()
        || !opencode.cwd.is_dir()
        || !safe_acp_launcher(&opencode.launcher)
    {
        return None;
    }
    let models: std::collections::BTreeSet<_> = noko_modelcatalog::FileProviderRegistry::open(root)
        .ok()?
        .catalog()
        .ok()?
        .models
        .into_iter()
        .filter(|model| model.backend == noko_modelcatalog::ExecutionBackend::OpenCodeAcp)
        .map(|model| model.id)
        .collect();
    let default_model = noko_modelcatalog::ExecutionBackend::OpenCodeAcp
        .acp_default_model()?
        .to_owned();
    if !models.contains(&default_model) {
        return None;
    }
    let mut grant = SdkWorkerGrant::opencode_acp(
        workflow,
        opencode.launcher,
        opencode.cwd,
        Duration::from_secs(120),
        1_048_576,
        1_048_576,
    );
    grant.models = models;
    grant.default_model = default_model;
    grant.allowed_tool_kinds = opencode.allowed_tool_kinds;
    if let Some(name) = opencode.api_key_env {
        if name.trim().is_empty() {
            return None;
        }
        let credential = kinko?
            .get(&name, tokio_util::sync::CancellationToken::new())
            .await
            .ok()?;
        if credential.trim().is_empty() {
            return None;
        }
        grant.credential = noko_ai_agents::core::SecretString::new(credential);
    }
    Some(grant)
}

/// Load an operator-configured pi RPC grant, resolving an optional credential via kinko.
pub async fn pi_grant(
    root: &Path,
    workflow: WorkflowId,
    kinko: Option<&noko_kinko::KinkoClient>,
) -> Option<SdkWorkerGrant> {
    let config: Config =
        toml::from_str(&std::fs::read_to_string(root.join("config.toml")).ok()?).ok()?;
    let pi = config.providers?.pi?;
    if !pi.launcher.is_absolute()
        || !pi.cwd.is_absolute()
        || !pi.cwd.is_dir()
        || !safe_acp_launcher(&pi.launcher)
    {
        return None;
    }
    let models: std::collections::BTreeSet<_> = noko_modelcatalog::FileProviderRegistry::open(root)
        .ok()?
        .catalog()
        .ok()?
        .models
        .into_iter()
        .filter(|model| model.backend == noko_modelcatalog::ExecutionBackend::PiRpc)
        .map(|model| model.id)
        .collect();
    let default_model = noko_modelcatalog::ExecutionBackend::PiRpc
        .acp_default_model()?
        .to_owned();
    if !models.contains(&default_model) {
        return None;
    }
    let mut grant = SdkWorkerGrant::pi_rpc(
        workflow,
        pi.launcher,
        pi.cwd,
        Duration::from_secs(120),
        1_048_576,
        1_048_576,
    );
    grant.models = models;
    grant.default_model = default_model;
    grant.allowed_tool_kinds = pi.allowed_tool_kinds;
    if let Some(name) = pi.api_key_env {
        if name.trim().is_empty() {
            return None;
        }
        let credential = kinko?
            .get(&name, tokio_util::sync::CancellationToken::new())
            .await
            .ok()?;
        if credential.trim().is_empty() {
            return None;
        }
        grant.credential = noko_ai_agents::core::SecretString::new(credential);
    }
    Some(grant)
}

/// Load a Cursor launcher only from operator configuration; malformed or unsafe
/// configurations cannot authorize the provider.
pub fn cursor_grant(root: &Path, workflow: WorkflowId) -> Option<SdkWorkerGrant> {
    let config: Config =
        toml::from_str(&std::fs::read_to_string(root.join("config.toml")).ok()?).ok()?;
    let cursor = config.providers?.cursor?;
    if !cursor.launcher.is_absolute()
        || !cursor.cwd.is_absolute()
        || !cursor.cwd.is_dir()
        || !safe_acp_launcher(&cursor.launcher)
    {
        return None;
    }
    let models: std::collections::BTreeSet<_> = noko_modelcatalog::manifest_models()
        .into_iter()
        .filter(|model| model.backend == noko_modelcatalog::ExecutionBackend::CursorAcp)
        .map(|model| model.id)
        .collect();
    let default_model = noko_modelcatalog::ExecutionBackend::CursorAcp
        .acp_default_model()?
        .to_owned();
    if !models.contains(&default_model) {
        return None;
    }
    let mut grant = SdkWorkerGrant::cursor_acp(
        workflow,
        cursor.launcher,
        cursor.cwd,
        Duration::from_secs(120),
        1_048_576,
        1_048_576,
    );
    grant.models = models;
    grant.default_model = default_model;
    Some(grant)
}

/// Load the operator-provisioned Kiro ACP launcher and catalog model policy.
pub fn kiro_grant(root: &Path, workflow: WorkflowId) -> Option<SdkWorkerGrant> {
    let config: Config =
        toml::from_str(&std::fs::read_to_string(root.join("config.toml")).ok()?).ok()?;
    let kiro = config.providers?.kiro?;
    if !kiro.launcher.is_absolute()
        || !kiro.cwd.is_absolute()
        || !kiro.cwd.is_dir()
        || !safe_acp_launcher(&kiro.launcher)
    {
        return None;
    }
    let models: std::collections::BTreeSet<_> = noko_modelcatalog::manifest_models()
        .into_iter()
        .filter(|model| model.backend == noko_modelcatalog::ExecutionBackend::KiroAcp)
        .map(|model| model.id)
        .collect();
    let default_model = noko_modelcatalog::ExecutionBackend::KiroAcp
        .acp_default_model()?
        .to_owned();
    if !models.contains(&default_model) {
        return None;
    }
    let mut grant = SdkWorkerGrant::kiro_acp(
        workflow,
        kiro.launcher,
        kiro.cwd,
        Duration::from_secs(120),
        1_048_576,
        1_048_576,
    );
    grant.models = models;
    grant.default_model = default_model;
    Some(grant)
}

/// Load the operator-provisioned Muse ACP launcher and catalog model policy.
pub fn muse_grant(root: &Path, workflow: WorkflowId) -> Option<SdkWorkerGrant> {
    let config: Config =
        toml::from_str(&std::fs::read_to_string(root.join("config.toml")).ok()?).ok()?;
    let muse = config.providers?.muse?;
    if !muse.launcher.is_absolute()
        || !muse.cwd.is_absolute()
        || !muse.cwd.is_dir()
        || !safe_acp_launcher(&muse.launcher)
    {
        return None;
    }
    let models: std::collections::BTreeSet<_> = noko_modelcatalog::manifest_models()
        .into_iter()
        .filter(|model| model.backend == noko_modelcatalog::ExecutionBackend::MuseAcp)
        .map(|model| model.id)
        .collect();
    let default_model = noko_modelcatalog::ExecutionBackend::MuseAcp
        .acp_default_model()?
        .to_owned();
    if default_model != "muse" || !models.contains(&default_model) {
        return None;
    }
    let mut grant = SdkWorkerGrant::muse_acp(
        workflow,
        muse.launcher,
        muse.cwd,
        Duration::from_secs(120),
        1_048_576,
        1_048_576,
    );
    grant.models = models;
    grant.default_model = default_model;
    Some(grant)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn extraction_grants_follow_each_manifest_model() {
        let (models, extractions) = openrouter_model_grants();
        assert!(models.contains("typesafe/jev-1.14"));
        assert!(!extractions.contains("typesafe/jev-1.14"));
        assert!(extractions.contains("perplexity/pplx-decider-v1.3"));
        assert!(extractions.is_subset(&models));
        for model in noko_modelcatalog::manifest_models()
            .into_iter()
            .filter(|model| models.contains(&model.id))
        {
            assert_eq!(
                extractions.contains(&model.id),
                model
                    .options
                    .get("allow_extractions")
                    .is_some_and(|value| value == "true")
            );
        }
    }

    #[tokio::test]
    async fn opencode_grant_uses_catalog_models_and_rejects_other_backends() {
        use noko_modelcatalog::{
            CustomModel, ExecutionBackend, FileProviderRegistry, ProviderId, ProviderInstance,
            ProviderKind,
        };
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let launcher = root.join("launcher");
        std::fs::write(&launcher, "fixture").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(
            root.join("config.toml"),
            format!(
                "[providers.opencode]\nlauncher = {:?}\ncwd = {:?}\nallowed_tool_kinds = ['execute']\n",
                launcher.to_str().unwrap(),
                root.to_str().unwrap()
            ),
        )
        .unwrap();
        let registry = FileProviderRegistry::open(&root).unwrap();
        registry
            .save(ProviderInstance {
                label: None,
                id: ProviderId::parse("custom-opencode").unwrap(),
                driver: ExecutionBackend::OpenCodeAcp,
                kind: ProviderKind::AcpAgent { launcher: None },
                env: vec![],
                custom_models: vec![CustomModel {
                    id: "openrouter/example/model".into(),
                    label: "Example".into(),
                    options: Default::default(),
                }],
            })
            .unwrap();
        let grant = opencode_grant(&root, WorkflowId::new("fixture").unwrap(), None)
            .await
            .unwrap();
        assert!(grant.models.contains("opencode"));
        assert!(grant.models.contains("openrouter/example/model"));
        assert!(!grant.models.contains("gpt-4o"));
        assert_eq!(grant.allowed_tool_kinds, ["execute".to_owned()].into());
    }

    #[tokio::test]
    async fn pi_grant_uses_only_pi_catalog_models() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let launcher = root.join("launcher");
        std::fs::write(&launcher, "fixture").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(
            root.join("config.toml"),
            format!(
                "[providers.pi]\nlauncher = {:?}\ncwd = {:?}\nallowed_tool_kinds = ['read']\n",
                launcher.to_str().unwrap(),
                root.to_str().unwrap()
            ),
        )
        .unwrap();
        let grant = pi_grant(&root, WorkflowId::new("fixture").unwrap(), None)
            .await
            .unwrap();
        assert_eq!(
            grant.kind,
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Pi
        );
        assert!(grant.models.contains("pi"));
        assert!(!grant.models.contains("gpt-4o"));
        assert_eq!(grant.allowed_tool_kinds, ["read".to_owned()].into());
        assert!(grant.credential.expose_secret().is_empty());
    }

    #[test]
    fn kiro_rejects_world_writable_launcher() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let launcher = root.join("launcher");
        std::fs::write(&launcher, "fixture").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o777)).unwrap();
        let config = format!(
            "[providers.kiro]\nlauncher = {:?}\ncwd = {:?}\n",
            launcher.to_str().unwrap(),
            root.to_str().unwrap()
        );
        std::fs::write(root.join("config.toml"), config).unwrap();
        assert!(kiro_grant(&root, WorkflowId::new("fixture").unwrap()).is_none());
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert!(kiro_grant(&root, WorkflowId::new("fixture").unwrap()).is_some());
    }

    #[test]
    fn muse_rejects_world_writable_launcher() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let launcher = root.join("launcher");
        std::fs::write(&launcher, "fixture").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o777)).unwrap();
        let config = format!(
            "[providers.muse]\nlauncher = {:?}\ncwd = {:?}\n",
            launcher.to_str().unwrap(),
            root.to_str().unwrap()
        );
        std::fs::write(root.join("config.toml"), config).unwrap();
        assert!(muse_grant(&root, WorkflowId::new("fixture").unwrap()).is_none());
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert!(muse_grant(&root, WorkflowId::new("fixture").unwrap()).is_some());
    }
}

/// Construct the same catalog-scoped grant from a validated parity launcher.
pub(crate) fn parity_worker_grant(
    root: &Path,
    workflow: WorkflowId,
    kind: noko_server::builtin_execution::sdk_worker::SdkWorkerKind,
    launcher: &noko_ai_agents::parity_overrides::LauncherOverride,
) -> Option<SdkWorkerGrant> {
    use noko_modelcatalog::ExecutionBackend;
    use noko_server::builtin_execution::sdk_worker::SdkWorkerKind;
    if !launcher.working_dir.is_dir() || !safe_acp_launcher(&launcher.launcher) {
        return None;
    }
    let backend = match kind {
        SdkWorkerKind::Cursor => ExecutionBackend::CursorAcp,
        SdkWorkerKind::Kiro => ExecutionBackend::KiroAcp,
        SdkWorkerKind::Muse => ExecutionBackend::MuseAcp,
        SdkWorkerKind::OpenCode => ExecutionBackend::OpenCodeAcp,
        SdkWorkerKind::Pi => ExecutionBackend::PiRpc,
        _ => return None,
    };
    let models = noko_modelcatalog::FileProviderRegistry::open(root)
        .ok()?
        .catalog()
        .ok()?
        .models
        .into_iter()
        .filter(|model| model.backend == backend)
        .map(|model| model.id)
        .collect();
    let default_model = backend.acp_default_model()?.to_owned();
    let mut grant = match kind {
        SdkWorkerKind::Cursor => SdkWorkerGrant::cursor_acp(
            workflow,
            launcher.launcher.clone(),
            launcher.working_dir.clone(),
            Duration::from_secs(120),
            1_048_576,
            1_048_576,
        ),
        SdkWorkerKind::Kiro => SdkWorkerGrant::kiro_acp(
            workflow,
            launcher.launcher.clone(),
            launcher.working_dir.clone(),
            Duration::from_secs(120),
            1_048_576,
            1_048_576,
        ),
        SdkWorkerKind::Muse => SdkWorkerGrant::muse_acp(
            workflow,
            launcher.launcher.clone(),
            launcher.working_dir.clone(),
            Duration::from_secs(120),
            1_048_576,
            1_048_576,
        ),
        SdkWorkerKind::OpenCode => SdkWorkerGrant::opencode_acp(
            workflow,
            launcher.launcher.clone(),
            launcher.working_dir.clone(),
            Duration::from_secs(120),
            1_048_576,
            1_048_576,
        ),
        SdkWorkerKind::Pi => SdkWorkerGrant::pi_rpc(
            workflow,
            launcher.launcher.clone(),
            launcher.working_dir.clone(),
            Duration::from_secs(120),
            1_048_576,
            1_048_576,
        ),
        _ => return None,
    };
    grant.models = models;
    if !grant.models.contains(&default_model) {
        return None;
    }
    grant.default_model = default_model;
    Some(grant)
}

#[cfg(all(test, unix))]
mod parity_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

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
    async fn validated_loopback_reaches_openrouter_grant() {
        use noko_modelcatalog::{
            DecisionEngine, EnvVarName, ExecutionBackend, ProviderId, ProviderInstance,
            ProviderKind,
        };
        let env = noko_sandbox::EnvMap::from([
            ("NOKO_PARITY_MODE".into(), "1".into()),
            (
                "NOKO_PARITY_OPENROUTER_BASE_URL".into(),
                "http://127.0.0.1:4321/api".into(),
            ),
        ]);
        let overrides = crate::composition::env::parity_overrides(&env).unwrap();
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
        let kinko = noko_kinko::KinkoClient::new(
            "/synthetic/kinko".into(),
            std::sync::Arc::new(SyntheticKinko),
        );
        let grant = openrouter_decisions_grant(
            &provider,
            &kinko,
            1,
            Duration::from_secs(1),
            tokio_util::sync::CancellationToken::new(),
            &overrides,
        )
        .await
        .unwrap();
        assert_eq!(grant.base_url, "http://127.0.0.1:4321/api");
        assert!(grant.allow_loopback_http);
        let default_grant = openrouter_decisions_grant(
            &provider,
            &kinko,
            1,
            Duration::from_secs(1),
            tokio_util::sync::CancellationToken::new(),
            &Default::default(),
        )
        .await
        .unwrap();
        assert!(!default_grant.allow_loopback_http);
    }

    #[test]
    fn captured_launcher_reaches_worker_grant() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let launcher = root.join("launcher");
        std::fs::write(&launcher, "fixture").unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let paths = noko_ai_agents::parity_overrides::LauncherOverride {
            launcher: launcher.clone(),
            working_dir: root.clone(),
        };
        let grant = parity_worker_grant(
            &root,
            WorkflowId::new("fixture").unwrap(),
            noko_server::builtin_execution::sdk_worker::SdkWorkerKind::Cursor,
            &paths,
        )
        .unwrap();
        assert_eq!(grant.acp_launcher, Some((launcher, root)));
    }
}
