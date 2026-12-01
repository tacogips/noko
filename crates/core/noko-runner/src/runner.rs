//! Runner pre-execution admission boundary.

pub mod dispatch;
pub mod execution;
pub mod fanout;
mod fanout_support;
pub mod local_routes;
pub mod rerun;

use std::sync::Arc;

use noko_workflow::validate::ValidationContext;

use crate::preflight::{self, PreflightError, PreflightRequest, ValidatedRun};

/// Application policy consulted after validation and before session persistence.
pub trait SessionExecutionAdmission: Send + Sync {
    fn admit(&self, run: &ValidatedRun) -> Result<(), String>;
}

/// Preparation failures, before any session mutation.
#[derive(Debug, thiserror::Error)]
pub enum RunnerPreparationError {
    #[error(transparent)]
    Preflight(#[from] PreflightError),
    #[error("session admission rejected: {0}")]
    Admission(String),
}

/// Runner configuration for the admission stage.
#[derive(Default)]
pub struct WorkflowRunner {
    pub admission: Option<Arc<dyn SessionExecutionAdmission>>,
}

impl WorkflowRunner {
    /// Validate and obtain admission before any caller persists a new session.
    /// This method prepares a run; it does not execute or create a session.
    pub fn prepare(
        &self,
        request: PreflightRequest<'_>,
        context: &ValidationContext<'_>,
    ) -> Result<ValidatedRun, RunnerPreparationError> {
        let run = preflight::preflight(request, context)?;
        if let Some(admission) = &self.admission {
            admission
                .admit(&run)
                .map_err(RunnerPreparationError::Admission)?;
        }
        Ok(run)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::{
        model::WorkflowDefinition,
        validate::{NodePayloads, PluginCatalog},
    };
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Admission {
        calls: AtomicUsize,
        allow: bool,
    }
    impl SessionExecutionAdmission for Admission {
        fn admit(&self, _: &ValidatedRun) -> Result<(), String> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.allow {
                Ok(())
            } else {
                Err("denied".into())
            }
        }
    }
    fn definition() -> WorkflowDefinition {
        WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap()
    }
    fn request(payloads: &NodePayloads) -> PreflightRequest<'_> {
        PreflightRequest {
            definition: definition(),
            payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: None,
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        }
    }
    #[test]
    fn admission_occurs_only_after_successful_preflight() {
        let admission = Arc::new(Admission {
            calls: AtomicUsize::new(0),
            allow: false,
        });
        let runner = WorkflowRunner {
            admission: Some(admission.clone()),
        };
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let payloads = NodePayloads::new();
        let mut invalid = request(&payloads);
        invalid.resume = true;
        assert!(matches!(
            runner.prepare(invalid, &context),
            Err(RunnerPreparationError::Preflight(_))
        ));
        assert_eq!(admission.calls.load(Ordering::SeqCst), 0);
        assert!(matches!(
            runner.prepare(request(&payloads), &context),
            Err(RunnerPreparationError::Admission(_))
        ));
        assert_eq!(admission.calls.load(Ordering::SeqCst), 1);
        assert!(
            WorkflowRunner::default()
                .prepare(request(&payloads), &context)
                .is_ok()
        );
    }
}
