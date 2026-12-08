//! Overlap configuration resolution and admission state.
use crate::RoutineError;
use serde::{Deserialize, Serialize};

/// Behavior when a new run overlaps an active run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OverlapPolicy {
    Skip,
    CancelRunning,
    Queue,
    Concurrent,
}

/// The configuration layer that supplied the policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OverlapSource {
    Binding,
    Workflow,
    Default,
}

/// Raw settings at a single configuration layer.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct OverlapSettings {
    pub policy: Option<String>,
    pub max_queued_runs: Option<i64>,
    pub max_concurrent_runs: Option<i64>,
}

/// Validated settings used for admission.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedOverlap {
    pub policy: OverlapPolicy,
    pub source: OverlapSource,
    pub max_queued_runs: Option<u32>,
    pub max_concurrent_runs: Option<u32>,
}

/// The settings in force and the layer that supplied their policy.
///
/// A binding with a policy replaces the workflow layer entirely. A binding without one
/// keeps the workflow (or default) policy and overrides each limit it does specify.
fn effective_settings(
    binding: Option<&OverlapSettings>,
    workflow: Option<&OverlapSettings>,
) -> (OverlapSettings, OverlapSource) {
    if let Some(b) = binding.filter(|s| s.policy.is_some()) {
        return (b.clone(), OverlapSource::Binding);
    }
    let mut settings = workflow.cloned().unwrap_or_default();
    let source = if settings.policy.is_some() {
        OverlapSource::Workflow
    } else {
        OverlapSource::Default
    };
    if let Some(b) = binding {
        settings.max_queued_runs = b.max_queued_runs.or(settings.max_queued_runs);
        settings.max_concurrent_runs = b.max_concurrent_runs.or(settings.max_concurrent_runs);
    }
    (settings, source)
}

/// Resolve the policy and limits across layers and validate them.
///
/// Every limit that takes part is validated, even one the selected policy ignores.
///
/// # Errors
/// An unknown policy, or a limit outside `1..=u32::MAX`.
pub fn resolve_overlap(
    binding: Option<&OverlapSettings>,
    workflow: Option<&OverlapSettings>,
) -> Result<ResolvedOverlap, RoutineError> {
    let (settings, source) = effective_settings(binding, workflow);
    let policy = match settings.policy.as_deref() {
        None | Some("skip") => OverlapPolicy::Skip,
        Some("cancelRunning") => OverlapPolicy::CancelRunning,
        Some("queue") => OverlapPolicy::Queue,
        Some("concurrent") => OverlapPolicy::Concurrent,
        Some(raw) => return Err(RoutineError::InvalidPolicy(raw.to_owned())),
    };
    let queued = settings
        .max_queued_runs
        .map(|n| {
            u32::try_from(n)
                .ok()
                .filter(|n| *n > 0)
                .ok_or(RoutineError::InvalidMaxQueuedRuns(n))
        })
        .transpose()?;
    let concurrent = settings
        .max_concurrent_runs
        .map(|n| {
            u32::try_from(n)
                .ok()
                .filter(|n| *n > 0)
                .ok_or(RoutineError::InvalidMaxConcurrentRuns(n))
        })
        .transpose()?;
    Ok(ResolvedOverlap {
        policy,
        source,
        max_queued_runs: if policy == OverlapPolicy::Queue {
            Some(queued.unwrap_or(1))
        } else {
            None
        },
        max_concurrent_runs: if policy == OverlapPolicy::Concurrent {
            concurrent
        } else {
            None
        },
    })
}

/// Current running and queued counts.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OverlapState {
    pub active: u32,
    pub queued: u32,
}

/// Result of admitting a run.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OverlapDecision {
    StartNow,
    SkipRun,
    CancelAndStart,
    Enqueue,
    RejectQueueFull,
}

impl OverlapState {
    /// Apply a policy to a new run. Uncapped active counts saturate at `u32::MAX`.
    pub fn admit(&mut self, resolved: &ResolvedOverlap) -> OverlapDecision {
        match resolved.policy {
            OverlapPolicy::Concurrent => {
                if resolved
                    .max_concurrent_runs
                    .is_some_and(|cap| self.active >= cap)
                {
                    OverlapDecision::SkipRun
                } else {
                    self.active = self.active.saturating_add(1);
                    OverlapDecision::StartNow
                }
            }
            OverlapPolicy::CancelRunning => {
                let decision = if self.active == 0 {
                    OverlapDecision::StartNow
                } else {
                    OverlapDecision::CancelAndStart
                };
                self.active = 1;
                decision
            }
            OverlapPolicy::Skip => {
                if self.active == 0 {
                    self.active = 1;
                    OverlapDecision::StartNow
                } else {
                    OverlapDecision::SkipRun
                }
            }
            OverlapPolicy::Queue => {
                if self.active == 0 {
                    self.active = 1;
                    OverlapDecision::StartNow
                } else if self.queued < resolved.max_queued_runs.unwrap_or(1) {
                    self.queued += 1;
                    OverlapDecision::Enqueue
                } else {
                    OverlapDecision::RejectQueueFull
                }
            }
        }
    }

    /// Complete one active run, returning whether a queued run was promoted.
    pub fn complete_one(&mut self, _resolved: &ResolvedOverlap) -> bool {
        if self.active == 0 {
            return false;
        }
        if self.queued > 0 {
            self.queued -= 1;
            true
        } else {
            self.active -= 1;
            false
        }
    }
}
