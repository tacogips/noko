//! Deterministic activity classification and probe registration.
use std::{collections::BTreeMap, sync::Arc};

use crate::{ObserveError, ProbeError};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

/// Observed activity state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ActivityVerdict {
    Active,
    Quiet,
    StalledSuspect,
    Unknown,
}

/// Boundaries in milliseconds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ActivityThresholds {
    pub active_ms: u64,
    pub stalled_ms: u64,
}
impl Default for ActivityThresholds {
    fn default() -> Self {
        Self {
            active_ms: 30_000,
            stalled_ms: 180_000,
        }
    }
}
/// Optional observations supplied by a backend probe.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActivityEvidence {
    pub observed_at: Option<DateTime<Utc>>,
    pub correlated_artifact_stale: Option<bool>,
    pub ambiguous_correlation: bool,
    pub detail: Option<String>,
}
/// Evidence and timing policy for classification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActivityInput {
    pub now: DateTime<Utc>,
    pub last_event_at: Option<DateTime<Utc>>,
    pub requires_correlated_artifact: bool,
    pub probe_evidence: Option<ActivityEvidence>,
    pub thresholds: ActivityThresholds,
}
/// Context supplied to a backend-specific probe.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProbeInput {
    pub now: DateTime<Utc>,
    pub session_id: noko_session::SessionId,
}
/// A read-only backend evidence provider.
pub trait Probe: Send + Sync {
    fn backend(&self) -> &str;
    fn assess(&self, input: &ProbeInput) -> Result<ActivityEvidence, ProbeError>;
}
/// Registry whose backend names are unique.
#[derive(Default)]
pub struct ProbeRegistry {
    probes: BTreeMap<String, Arc<dyn Probe>>,
}
impl ProbeRegistry {
    /// Register a uniquely named backend probe.
    pub fn register(&mut self, probe: Arc<dyn Probe>) -> Result<(), ObserveError> {
        let name = probe.backend().to_owned();
        if name.trim().is_empty() || self.probes.contains_key(&name) {
            return Err(ObserveError::DuplicateProbe(name));
        }
        self.probes.insert(name, probe);
        Ok(())
    }
    /// Request evidence from a registered backend.
    pub fn assess(
        &self,
        backend: &str,
        input: &ProbeInput,
    ) -> Result<ActivityEvidence, ObserveError> {
        self.probes
            .get(backend)
            .ok_or_else(|| ObserveError::MissingProbe(backend.to_owned()))?
            .assess(input)
            .map_err(Into::into)
    }
}
/// Classify from the latest timestamp; future or ambiguous evidence is unknown.
#[must_use]
pub fn classify_activity(input: &ActivityInput) -> ActivityVerdict {
    let evidence = input.probe_evidence.as_ref();
    if evidence.is_some_and(|e| e.ambiguous_correlation) {
        return ActivityVerdict::Unknown;
    }
    let timestamps = [input.last_event_at, evidence.and_then(|e| e.observed_at)];
    if timestamps.iter().flatten().any(|at| *at > input.now) {
        return ActivityVerdict::Unknown;
    }
    let Some(latest) = timestamps.into_iter().flatten().max() else {
        return ActivityVerdict::Unknown;
    };
    let Ok(age) = u64::try_from((input.now - latest).num_milliseconds()) else {
        return ActivityVerdict::Unknown;
    };
    if age <= input.thresholds.active_ms {
        ActivityVerdict::Active
    } else if age < input.thresholds.stalled_ms {
        ActivityVerdict::Quiet
    } else if !input.requires_correlated_artifact {
        ActivityVerdict::StalledSuspect
    } else {
        match evidence.and_then(|e| e.correlated_artifact_stale) {
            Some(true) => ActivityVerdict::StalledSuspect,
            Some(false) => ActivityVerdict::Quiet,
            None => ActivityVerdict::Unknown,
        }
    }
}
