//! Operator-owned provider grant provisioning.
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

#[derive(Deserialize)]
struct Config {
    providers: Option<Providers>,
}
#[derive(Deserialize)]
struct Providers {
    cursor: Option<Cursor>,
    kiro: Option<Cursor>,
}
#[derive(Deserialize)]
struct Cursor {
    launcher: PathBuf,
    cwd: PathBuf,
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

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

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
}
