//! A bounded, stdin-only client for the kinko executable.
mod error;
pub use error::KinkoError;

use chrono::Utc;
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, TerminationProfile};
use noko_redact::Redactor;
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(15);
pub const DEFAULT_OUTPUT_LIMIT: u64 = 1 << 20;

pub struct KinkoClient {
    executable: PathBuf,
    runner: Arc<dyn ProcessRunner>,
    default_timeout: Duration,
    profile: Option<String>,
    redactor: Option<Redactor>,
    output_limit: u64,
}

pub fn validate_key(key: &str) -> Result<(), KinkoError> {
    if key.is_empty()
        || key.starts_with('-')
        || key.chars().any(|c| c == '=' || c <= ' ' || c == '\u{7f}')
    {
        return Err(KinkoError::InvalidKey);
    }
    Ok(())
}
pub fn validate_value(value: &str) -> Result<(), KinkoError> {
    if value.is_empty() || value.contains(['\n', '\r', '\0']) {
        return Err(KinkoError::InvalidValue);
    }
    Ok(())
}
impl KinkoClient {
    pub fn new(executable: PathBuf, runner: Arc<dyn ProcessRunner>) -> Self {
        Self {
            executable,
            runner,
            default_timeout: DEFAULT_TIMEOUT,
            profile: None,
            redactor: None,
            output_limit: DEFAULT_OUTPUT_LIMIT,
        }
    }
    #[must_use]
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.default_timeout = timeout;
        self
    }
    #[must_use]
    pub fn with_profile(mut self, profile: impl Into<String>) -> Self {
        self.profile = Some(profile.into());
        self
    }
    #[must_use]
    pub fn with_redactor(mut self, redactor: Redactor) -> Self {
        self.redactor = Some(redactor);
        self
    }
    #[must_use]
    pub fn with_output_limit(mut self, limit: u64) -> Self {
        self.output_limit = limit;
        self
    }
    pub async fn get(&self, key: &str, cancel: CancellationToken) -> Result<String, KinkoError> {
        validate_key(key)?;
        let result = self
            .execute(
                "get",
                vec![
                    "get".into(),
                    key.into(),
                    "--reveal".into(),
                    "--force".into(),
                ],
                None,
                None,
                cancel,
            )
            .await?;
        Ok(String::from_utf8_lossy(&result.stdout)
            .trim_matches([' ', '\t', '\r', '\n'])
            .to_owned())
    }
    pub async fn set_key(
        &self,
        key: &str,
        value: &str,
        cancel: CancellationToken,
    ) -> Result<(), KinkoError> {
        validate_key(key)?;
        validate_value(value)?;
        self.execute(
            "set-key",
            vec!["set-key".into(), key.into(), "--confirm=false".into()],
            Some(value.as_bytes().to_vec()),
            Some(value),
            cancel,
        )
        .await?;
        Ok(())
    }
    pub async fn set(
        &self,
        scope: &str,
        key: &str,
        value: &str,
        cancel: CancellationToken,
    ) -> Result<(), KinkoError> {
        validate_key(key)?;
        validate_value(value)?;
        if scope.starts_with('-') || scope.contains(['\0', '\n']) {
            return Err(KinkoError::InvalidKey);
        }
        let mut args = vec!["set".into(), "--force".into()];
        if !scope.is_empty() {
            args.extend(["--path".into(), scope.into()]);
        }
        self.execute(
            "set",
            args,
            Some(format!("{key}={value}\n").into_bytes()),
            Some(value),
            cancel,
        )
        .await?;
        Ok(())
    }
    pub async fn delete(&self, key: &str, cancel: CancellationToken) -> Result<(), KinkoError> {
        validate_key(key)?;
        self.execute(
            "delete",
            vec!["delete".into(), key.into(), "--yes".into()],
            None,
            None,
            cancel,
        )
        .await?;
        Ok(())
    }
    async fn execute(
        &self,
        op: &str,
        mut args: Vec<String>,
        stdin: Option<Vec<u8>>,
        secret: Option<&str>,
        cancel: CancellationToken,
    ) -> Result<RunResult, KinkoError> {
        if !self.executable.is_absolute() {
            return Err(KinkoError::NotInstalled);
        }
        if let Some(profile) = &self.profile {
            args.extend(["--profile".into(), profile.clone()]);
        }
        let mut spec = CommandSpec::new(&self.executable);
        spec.args = args;
        spec.stdin = stdin;
        spec.termination = TerminationProfile::TerminateGroup;
        spec.deadline = Some(
            chrono::Duration::from_std(self.default_timeout)
                .ok()
                .and_then(|d| Utc::now().checked_add_signed(d))
                .ok_or_else(|| ProcrunError::InvalidCommand("timeout is out of range".into()))?,
        );
        spec.output_limit = Some(self.output_limit);
        let result = self
            .runner
            .run(spec, cancel)
            .await
            .map_err(|err| match err {
                ProcrunError::Launch(ref e) if e.kind() == std::io::ErrorKind::NotFound => {
                    KinkoError::NotInstalled
                }
                ProcrunError::Launch(ref e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
                    KinkoError::PermissionDenied
                }
                other => KinkoError::Process(other),
            })?;
        if result.truncated {
            return Err(KinkoError::OutputLimitExceeded);
        }
        if result.exit_code == 0 && !result.signaled {
            return Ok(result);
        }
        let stderr = String::from_utf8_lossy(&result.stderr);
        let marker = stderr.trim();
        if !result.signaled {
            match (result.exit_code, marker) {
                (1, "secret not found") if op == "get" || op == "delete" => {
                    return Err(KinkoError::NotFound);
                }
                (1, "locked") | (12, "Vault mutation in progress.") => {
                    return Err(KinkoError::Locked);
                }
                (13, "Failed to load vault.") => {
                    return Err(KinkoError::Unavailable("vault could not be loaded".into()));
                }
                (10, "password verification failed") => return Err(KinkoError::PermissionDenied),
                _ => {}
            }
        }
        let mut active = Redactor::with_min_secret_len(1);
        if let Some(value) = secret {
            active.register_secret(value);
        }
        let mut scrubbed = active.redact_str(&stderr);
        if let Some(value) = secret
            && value.trim().is_empty()
        {
            scrubbed = scrubbed.replace(value, "[REDACTED]");
        }
        if let Some(redactor) = &self.redactor {
            scrubbed = redactor.redact_str(&scrubbed);
        }
        Err(KinkoError::CommandFailed {
            exit_code: result.exit_code,
            stderr: scrubbed,
        })
    }
}
