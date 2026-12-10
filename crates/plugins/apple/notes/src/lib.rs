#![forbid(unsafe_code)]
//! Notes automation with an injected OSA runner.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

pub mod templates;
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_filestore::CacheStore;
use noko_plugin_apple_osa::classify_osa_error;
pub use noko_plugin_apple_osa::{OsaError, OsaRunner, SystemOsaRunner};
use noko_plugin_apple_writeretry::execute_write_with_retry;

/// Notes domain executor. Templates are separated from execution to allow inspection.
pub struct Notes<'a, R: OsaRunner + ?Sized> {
    pub config: &'a AppleConfig,
    pub runner: &'a R,
}
impl<R: OsaRunner + ?Sized> Notes<'_, R> {
    fn enabled(&self) -> Result<(), AppleError> {
        if self.config.domains.notes {
            Ok(())
        } else {
            Err(AppleError::coded(
                ErrorCode::DomainDisabled,
                "Notes domain is disabled",
            ))
        }
    }
    /// Execute a read-only Notes template.
    pub async fn read(&self, script: &templates::ReadScript) -> Result<String, AppleError> {
        self.enabled()?;
        self.runner.run(script.as_str()).await.map_err(osa_error)
    }
    /// Execute a framed mutation, retrying only before dispatch is proven.
    pub async fn write(&self, script: &templates::MutationScript) -> Result<String, AppleError> {
        self.enabled()?;
        execute_write_with_retry(&self.config.write_retry, || async {
            self.runner
                .run_with_evidence(script.as_str())
                .await
                .map(|output| output.stdout)
                .map_err(|error| {
                    let (failure, code) = classify_osa_error(&error, false);
                    (AppleError::coded(code, "Notes automation failed"), failure)
                })
        })
        .await
        .map_err(|(error, _)| error)
    }
    /// Store exported attachment bytes in the configured private cache.
    pub fn materialize_attachment(&self, name: &str, bytes: &[u8]) -> Result<(), AppleError> {
        self.enabled()?;
        if bytes.len() as u64 > self.config.limits.max_attachment_bytes {
            return Err(AppleError::coded(
                ErrorCode::StorageError,
                "Attachment exceeds configured limit",
            ));
        }
        CacheStore::open(&self.config.storage.cache_dir)?.write(name, bytes)
    }
}
fn osa_error(error: OsaError) -> AppleError {
    let (_, code) = classify_osa_error(&error, false);
    AppleError::coded(code, "Notes automation failed")
}
