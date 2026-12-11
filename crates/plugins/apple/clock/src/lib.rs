#![forbid(unsafe_code)]
//! Clock alarm operations using an injected automation runner.

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

pub mod templates;

use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_osa::{OsaError, OsaRunner, classify_osa_error};
use noko_plugin_apple_writeretry::execute_write_with_retry;
use serde::{Deserialize, Serialize};

/// An alarm as reported by Clock's accessibility interface.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Alarm {
    pub label: String,
    pub time: String,
    pub enabled: bool,
}

/// Changes to an alarm's displayed label and time.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AlarmInput {
    pub label: String,
    pub time: String,
}

/// Clock operations with explicitly supplied configuration and runner.
pub struct Clock<'a, R: OsaRunner + ?Sized> {
    config: &'a AppleConfig,
    runner: &'a R,
}

impl<'a, R: OsaRunner + ?Sized> Clock<'a, R> {
    #[must_use]
    pub fn new(config: &'a AppleConfig, runner: &'a R) -> Self {
        Self { config, runner }
    }

    pub(crate) fn enabled(&self) -> Result<(), AppleError> {
        if self.config.domains.clock {
            Ok(())
        } else {
            Err(AppleError::coded(
                ErrorCode::DomainDisabled,
                "Clock is disabled",
            ))
        }
    }

    /// Read alarms without mutating them.
    pub async fn alarms(&self) -> Result<Vec<Alarm>, AppleError> {
        self.enabled()?;
        let output = self
            .runner
            .run(&templates::alarms())
            .await
            .map_err(read_error)?;
        serde_json::from_str(&output)
            .map_err(|_| AppleError::coded(ErrorCode::NativeFailure, "Invalid Clock response"))
    }

    /// Create an alarm.
    pub async fn create(&self, input: &AlarmInput) -> Result<(), AppleError> {
        self.enabled()?;
        self.write(templates::create(input)?).await
    }

    /// Set an existing alarm's enabled state.
    pub async fn toggle(&self, label: &str, enabled: bool) -> Result<(), AppleError> {
        self.resolve(label).await?;
        self.write(templates::toggle(label, enabled)?).await
    }

    /// Change an existing alarm.
    pub async fn update(&self, label: &str, input: &AlarmInput) -> Result<(), AppleError> {
        self.resolve(label).await?;
        self.write(templates::update(label, input)?).await
    }

    /// Delete an existing alarm.
    pub async fn delete(&self, label: &str) -> Result<(), AppleError> {
        self.resolve(label).await?;
        self.write(templates::delete(label)?).await
    }

    async fn resolve(&self, label: &str) -> Result<(), AppleError> {
        let alarms = self.alarms().await?;
        match alarms.iter().filter(|alarm| alarm.label == label).count() {
            0 => Err(AppleError::coded(ErrorCode::NotFound, "Alarm not found")),
            1 => Ok(()),
            _ => Err(AppleError::coded(
                ErrorCode::AmbiguousTarget,
                "Multiple alarms match the label",
            )),
        }
    }

    async fn write(&self, script: String) -> Result<(), AppleError> {
        self.enabled()?;
        execute_write_with_retry(&self.config.write_retry, || async {
            self.runner
                .run_with_evidence(&script)
                .await
                .map(|_| ())
                .map_err(|error| {
                    let (failure, code) = classify_osa_error(&error, false);
                    (AppleError::coded(code, "Clock automation failed"), failure)
                })
        })
        .await
        .map_err(|(error, _)| error)
    }
}

fn read_error(error: OsaError) -> AppleError {
    let (_, code) = classify_osa_error(&error, false);
    AppleError::coded(code, "Clock automation failed")
}
