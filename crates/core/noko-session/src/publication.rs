//! Staged publication with a caller-owned atomic commit boundary.
use crate::outputschema::{OutputSchemaError, ValidationStatus, ValidatorOptions, validate_output};
use noko_fsafe::Root;
use serde_json::Value;

/// A candidate output and its validation contract.
pub struct Candidate {
    pub value: Value,
    pub schema: Value,
    pub completion_passed: bool,
    pub stage_path: String,
    pub nested: bool,
}
/// Published output returned by a commit implementation.
#[derive(Debug, Clone, PartialEq)]
pub struct Publication {
    pub value: Value,
}
/// Failure before or during publication.
#[derive(Debug, thiserror::Error)]
pub enum PublicationError {
    #[error(transparent)]
    Schema(#[from] OutputSchemaError),
    #[error("candidate rejected")]
    Rejected,
    #[error("publication staging: {0}")]
    Staging(String),
    #[error("publication: {0}")]
    Backend(String),
}
/// Normalize routing metadata before selecting a branch.
pub trait RoutingReconciler {
    fn reconcile(&self, value: &Value) -> Result<Value, PublicationError>;
}
/// Evaluate branch predicates for the reconciled candidate.
pub trait BranchEvaluator {
    fn evaluate(&self, value: &Value) -> Result<Value, PublicationError>;
}
/// Select the route using evaluated branch information.
pub trait RoutingDecider {
    fn decide(&self, value: &Value) -> Result<Value, PublicationError>;
}
/// Final check before the transaction commits.
pub trait PreCommitHook {
    fn before_commit(&self, value: &Value) -> Result<(), PublicationError>;
}
/// Backend must commit nested publication and its reservation atomically.
pub trait PublicationCommitter {
    fn commit_publication(&self, value: &Value) -> Result<Publication, PublicationError>;
    fn commit_nested_publication(&self, value: &Value) -> Result<Publication, PublicationError>;
}
/// Publication entry point.
pub trait Publisher {
    fn publish(&self, candidate: &Candidate) -> Result<Publication, PublicationError>;
}
/// Uses a pinned filesystem root to stage before invoking the pre-commit and commit hooks.
pub struct StagedPublisher<'a> {
    pub root: &'a Root,
    pub reconciler: &'a dyn RoutingReconciler,
    pub branch_evaluator: &'a dyn BranchEvaluator,
    pub decider: &'a dyn RoutingDecider,
    pub pre_commit: &'a dyn PreCommitHook,
    pub committer: &'a dyn PublicationCommitter,
    pub options: ValidatorOptions,
}
impl Publisher for StagedPublisher<'_> {
    fn publish(&self, candidate: &Candidate) -> Result<Publication, PublicationError> {
        let reconciled = self.reconciler.reconcile(&candidate.value)?;
        if validate_output(
            &candidate.schema,
            &reconciled,
            candidate.completion_passed,
            &self.options,
        )? != ValidationStatus::Accepted
        {
            return Err(PublicationError::Rejected);
        }
        let evaluated = self.branch_evaluator.evaluate(&reconciled)?;
        let routed = self.decider.decide(&evaluated)?;
        if validate_output(
            &candidate.schema,
            &routed,
            candidate.completion_passed,
            &self.options,
        )? != ValidationStatus::Accepted
        {
            return Err(PublicationError::Rejected);
        }
        let mut stage = routed.clone();
        stage.sort_all_objects();
        let bytes = serde_json::to_vec(&stage)
            .map_err(|error| PublicationError::Staging(error.to_string()))?;
        self.root
            .write_atomic(&candidate.stage_path, &bytes, 0o600)
            .map_err(|error| PublicationError::Staging(error.to_string()))?;
        self.pre_commit.before_commit(&routed)?;
        if candidate.nested {
            self.committer.commit_nested_publication(&routed)
        } else {
            self.committer.commit_publication(&routed)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::outputschema::regex_engine::with_test_elapsed;
    use serde_json::json;
    use std::{cell::Cell, time::Duration};

    struct Hooks {
        commits: Cell<usize>,
    }
    impl RoutingReconciler for Hooks {
        fn reconcile(&self, value: &Value) -> Result<Value, PublicationError> {
            Ok(value.clone())
        }
    }
    impl BranchEvaluator for Hooks {
        fn evaluate(&self, value: &Value) -> Result<Value, PublicationError> {
            Ok(value.clone())
        }
    }
    impl RoutingDecider for Hooks {
        fn decide(&self, value: &Value) -> Result<Value, PublicationError> {
            Ok(value.clone())
        }
    }
    impl PreCommitHook for Hooks {
        fn before_commit(&self, _: &Value) -> Result<(), PublicationError> {
            Ok(())
        }
    }
    impl PublicationCommitter for Hooks {
        fn commit_publication(&self, value: &Value) -> Result<Publication, PublicationError> {
            self.commits.set(self.commits.get() + 1);
            Ok(Publication {
                value: value.clone(),
            })
        }
        fn commit_nested_publication(
            &self,
            value: &Value,
        ) -> Result<Publication, PublicationError> {
            self.commit_publication(value)
        }
    }
    #[test]
    fn staged_output_matches_feature_off_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let root = Root::open(dir.path(), false, None).unwrap();
        let hooks = Hooks {
            commits: Cell::new(0),
        };
        let publisher = StagedPublisher {
            root: &root,
            reconciler: &hooks,
            branch_evaluator: &hooks,
            decider: &hooks,
            pre_commit: &hooks,
            committer: &hooks,
            options: ValidatorOptions::default(),
        };
        let candidate = Candidate {
            value: serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap(),
            schema: json!({"type":"object"}),
            completion_passed: true,
            stage_path: "stage".into(),
            nested: false,
        };
        publisher.publish(&candidate).unwrap();
        assert_eq!(
            std::fs::read(dir.path().join("stage")).unwrap(),
            br#"{"a":3,"z":{"a":2,"z":1}}"#
        );
    }
    #[test]
    fn over_budget_fast_match_never_stages_or_commits() {
        let dir = tempfile::tempdir().unwrap();
        let root = Root::open(dir.path(), false, None).unwrap();
        let hooks = Hooks {
            commits: Cell::new(0),
        };
        let publisher = StagedPublisher {
            root: &root,
            reconciler: &hooks,
            branch_evaluator: &hooks,
            decider: &hooks,
            pre_commit: &hooks,
            committer: &hooks,
            options: ValidatorOptions {
                pattern_match_timeout: Duration::from_millis(1),
                backtrack_limit: 100,
            },
        };
        let candidate = Candidate {
            value: json!({"x":"aaaaab"}),
            schema: json!({"type":"object","properties":{"x":{"pattern":"(a+)+b"}}}),
            completion_passed: true,
            stage_path: "stage".into(),
            nested: false,
        };
        let result = with_test_elapsed(Duration::from_millis(2), || publisher.publish(&candidate));
        assert!(
            matches!(result, Err(PublicationError::Schema(OutputSchemaError::PatternMatchTimeout { path, pattern })) if path == "$.x" && pattern == "(a+)+b")
        );
        assert_eq!(hooks.commits.get(), 0);
        assert!(!dir.path().join("stage").exists());
    }
}
