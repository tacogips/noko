//! Apple Container admission prerequisites.
use std::path::{Path, PathBuf};

#[cfg(target_os = "macos")]
mod cli;
#[cfg(target_os = "macos")]
mod custody;
#[cfg(target_os = "macos")]
pub(super) mod launch;
#[cfg(target_os = "macos")]
mod stage;
#[cfg(target_os = "macos")]
pub(super) mod tool;
#[cfg(target_os = "macos")]
pub use custody::AppleRecoveryReport;
#[cfg(all(test, target_os = "macos"))]
mod launch_drift_tests;
#[cfg(all(test, target_os = "macos"))]
mod tests;
#[cfg(all(test, target_os = "macos"))]
mod tool_tests;

/// Configuration for admission of a locally installed Apple Container CLI.
#[derive(Debug, Clone)]
pub struct AppleCliConfig {
    pub cli_path: PathBuf,
    pub allowed_versions: Vec<String>,
    pub trust_admin_group: bool,
}

/// A failure to establish Apple Container launch authority.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum AppleAdmissionError {
    #[error("Apple Container is unsupported")]
    Unsupported,
    #[error("invalid Apple Container CLI path")]
    CliPath,
    #[error("Apple Container CLI is not a Mach-O executable")]
    CliNotMachO,
    #[error("Apple Container CLI has an untrusted owner")]
    CliOwner,
    #[error("Apple Container CLI has unsafe permissions")]
    CliWritable,
    #[error("Apple Container CLI ancestor has unsafe permissions")]
    AncestorWritable,
    #[error("Apple Container CLI installation layout is invalid")]
    CliLayout,
    #[error("Apple Container version probe failed")]
    VersionProbe,
    #[error("Apple Container CLI version is not allowed")]
    VersionNotAllowed,
    #[error("Apple Container custody root is unsafe")]
    CustodyRoot,
    #[error("Apple Container custody backlog exceeds its limit")]
    CustodyBacklog,
    #[error("Apple Container process failed")]
    Process(#[source] noko_procrun::ProcrunError),
}

/// Evidence of a verified executable; verification alone does not permit launch.
pub struct VerifiedAppleCli {
    #[cfg(target_os = "macos")]
    cli_path: PathBuf,
    #[cfg(target_os = "macos")]
    install_root: PathBuf,
    #[cfg(target_os = "macos")]
    version: String,
    #[cfg(target_os = "macos")]
    identity: cli::Identity,
    #[cfg(target_os = "macos")]
    trust_admin_group: bool,
    #[cfg(not(target_os = "macos"))]
    _private: (),
}

/// Authority over durable mount staging, unavailable until its provider exists.
pub struct MountStagingCustody {
    #[cfg(target_os = "macos")]
    _root: noko_fsafe::Root,
    #[cfg(target_os = "macos")]
    _records: noko_fsafe::Root,
    #[cfg(target_os = "macos")]
    _stages: noko_fsafe::Root,
    #[cfg(target_os = "macos")]
    _lock: noko_flock::LockFile,
    #[cfg(target_os = "macos")]
    cli_sha256: String,
    #[cfg(not(target_os = "macos"))]
    _private: (),
}

/// A verified CLI paired with durable staging authority.
pub struct AppleContainerAdmission {
    #[cfg(target_os = "macos")]
    cli: VerifiedAppleCli,
    #[cfg(target_os = "macos")]
    custody: MountStagingCustody,
    #[cfg(target_os = "macos")]
    projection: Option<crate::plugin_projection::PluginProjection>,
    #[cfg(not(target_os = "macos"))]
    _private: (),
}

#[cfg(target_os = "macos")]
impl AppleContainerAdmission {
    /// Pair a verified executable with the associated staging authority.
    pub fn new(cli: VerifiedAppleCli, custody: MountStagingCustody) -> Self {
        Self {
            cli,
            custody,
            projection: None,
        }
    }
    /// Bind catalog executables to explicitly supplied environment and node authority.
    /// Plugin IPC remains unavailable until its transport is independently proven.
    pub fn with_plugin_projection(
        mut self,
        policy: &crate::plugin_projection::PluginProjectionPolicy,
        candidates: &[crate::plugin_projection::PluginExecutable],
        guest_bin: &Path,
    ) -> Result<Self, crate::SandboxError> {
        self.projection = Some(crate::plugin_projection::resolve_plugin_projection(
            policy, candidates, guest_bin,
        )?);
        Ok(self)
    }
    pub(crate) fn storage_command(
        &self,
        args: Vec<String>,
    ) -> Result<noko_procrun::CommandSpec, crate::SandboxError> {
        self.cli.rebind()?;
        Ok(self.cli.command(args))
    }
    /// Canonical path verified at admission.
    #[must_use]
    pub fn cli_path(&self) -> &Path {
        &self.cli.cli_path
    }
    /// Version verified at admission.
    #[must_use]
    pub fn version(&self) -> &str {
        &self.cli.version
    }
}

#[cfg(not(target_os = "macos"))]
impl AppleContainerAdmission {
    /// Canonical path verified at admission.
    #[must_use]
    pub fn cli_path(&self) -> &Path {
        unreachable!("admission cannot be constructed on this host")
    }
    /// Version verified at admission.
    #[must_use]
    pub fn version(&self) -> &str {
        unreachable!("admission cannot be constructed on this host")
    }
}
