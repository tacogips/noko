use crate::{ExecutionBackend, ModelEntry, ProviderId, ProviderInstance, ProviderKind};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Availability {
    Available,
    MissingBinary,
    MissingCredential,
    Unauthenticated,
    Error(String),
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderReport {
    pub instance_id: ProviderId,
    pub driver: ExecutionBackend,
    pub availability: Availability,
    pub version: Option<String>,
    pub reported_models: Vec<ModelEntry>,
    pub checked_at: u64,
}
pub trait BinaryLocator: Send + Sync {
    fn locate(&self, binary: &str) -> Option<PathBuf>;
}
/// Passive version and credential-presence checks.
///
/// The supplied runner must honor `CommandSpec::deadline` and clean up its
/// subprocess before returning; the outer timeout can drop its future.
pub struct PassiveProbe {
    pub locator: Arc<dyn BinaryLocator>,
    pub runner: Arc<dyn noko_procrun::ProcessRunner>,
    pub timeout: Duration,
}
impl PassiveProbe {
    pub fn new(
        locator: Arc<dyn BinaryLocator>,
        runner: Arc<dyn noko_procrun::ProcessRunner>,
    ) -> Self {
        Self {
            locator,
            runner,
            timeout: Duration::from_secs(5),
        }
    }
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }
    pub async fn availability(
        &self,
        inst: &ProviderInstance,
        env: &BTreeMap<String, String>,
    ) -> ProviderReport {
        let mut report = ProviderReport {
            instance_id: inst.id.clone(),
            driver: inst.driver,
            availability: Availability::Available,
            version: None,
            reported_models: vec![],
            checked_at: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs(),
        };
        let binary = match &inst.kind {
            ProviderKind::ApiKey { api_key_env, .. } => {
                if !env.contains_key(api_key_env.as_str()) {
                    report.availability = Availability::MissingCredential;
                }
                return report;
            }
            ProviderKind::DecisionEngine { api_key_env, .. } => {
                if !env.contains_key(api_key_env.as_str())
                    || inst.env.iter().any(|name| !env.contains_key(name.as_str()))
                {
                    report.availability = Availability::MissingCredential;
                }
                return report;
            }
            ProviderKind::CliAgent { binary } => self.locator.locate(binary),
            ProviderKind::AcpAgent { launcher } => launcher
                .as_ref()
                .and_then(|p| p.to_str())
                .and_then(|p| self.locator.locate(p)),
        };
        let Some(path) = binary else {
            report.availability = Availability::MissingBinary;
            return report;
        };
        let mut spec = noko_procrun::CommandSpec::new(path);
        spec.args.push("--version".into());
        spec.inherit_env = false;
        spec.stdout_limit = Some(4096);
        spec.stderr_limit = Some(4096);
        spec.output_limit = Some(8192);
        spec.deadline = SystemTime::now().checked_add(self.timeout).map(Into::into);
        let mut future = std::pin::pin!(self.runner.run(spec, Default::default()));
        match tokio::time::timeout(
            self.timeout.saturating_add(Duration::from_secs(2)),
            &mut future,
        )
        .await
        {
            Ok(Ok(output)) if output.exit_code == 0 && !output.signaled => {
                report.version = Some(String::from_utf8_lossy(&output.stdout).trim().to_owned());
            }
            Ok(Ok(_)) => report.availability = Availability::Error("version command failed".into()),
            Ok(Err(noko_procrun::ProcrunError::Timeout)) => {
                report.availability = Availability::Error("version command timed out".into())
            }
            Ok(Err(_)) => {
                report.availability = Availability::Error("version command failed".into())
            }
            Err(_) => {
                report.availability = Availability::Error("version command timed out".into());
            }
        }
        report
    }
}
