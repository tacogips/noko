use noko_fsafe::Root;
use noko_session::{
    BranchEvaluator, Candidate, PreCommitHook, Publication, PublicationCommitter, PublicationError,
    Publisher, RoutingDecider, RoutingReconciler, StagedPublisher,
    outputschema::{OutputSchemaError, ValidatorOptions},
};
use serde_json::{Value, json};
use std::{sync::Mutex, time::Duration};

struct Hooks {
    calls: Mutex<Vec<&'static str>>,
    fail: bool,
}
impl RoutingReconciler for Hooks {
    fn reconcile(&self, value: &Value) -> Result<Value, PublicationError> {
        self.calls.lock().unwrap().push("reconcile");
        Ok(value.clone())
    }
}
impl BranchEvaluator for Hooks {
    fn evaluate(&self, value: &Value) -> Result<Value, PublicationError> {
        self.calls.lock().unwrap().push("branch");
        Ok(value.clone())
    }
}
impl RoutingDecider for Hooks {
    fn decide(&self, value: &Value) -> Result<Value, PublicationError> {
        self.calls.lock().unwrap().push("decide");
        Ok(value.clone())
    }
}
impl PreCommitHook for Hooks {
    fn before_commit(&self, _: &Value) -> Result<(), PublicationError> {
        self.calls.lock().unwrap().push("hook");
        if self.fail {
            Err(PublicationError::Backend("hook failed".into()))
        } else {
            Ok(())
        }
    }
}
impl PublicationCommitter for Hooks {
    fn commit_publication(&self, value: &Value) -> Result<Publication, PublicationError> {
        self.calls.lock().unwrap().push("commit");
        Ok(Publication {
            value: value.clone(),
        })
    }
    fn commit_nested_publication(&self, value: &Value) -> Result<Publication, PublicationError> {
        self.calls.lock().unwrap().push("nested");
        Ok(Publication {
            value: value.clone(),
        })
    }
}
#[test]
fn staged_hook_failure_and_timeout_never_commit() {
    let dir = tempfile::tempdir().unwrap();
    let root = Root::open(dir.path(), false, None).unwrap();
    let hooks = Hooks {
        calls: Mutex::new(vec![]),
        fail: true,
    };
    let publisher = StagedPublisher {
        root: &root,
        reconciler: &hooks,
        branch_evaluator: &hooks,
        decider: &hooks,
        pre_commit: &hooks,
        committer: &hooks,
        options: ValidatorOptions {
            pattern_match_timeout: Duration::from_secs(2),
            backtrack_limit: 100,
        },
    };
    let mut candidate = Candidate {
        value: json!({"x":"ok"}),
        schema: json!({"type":"object"}),
        completion_passed: true,
        stage_path: "stage".into(),
        nested: false,
    };
    assert!(publisher.publish(&candidate).is_err());
    assert_eq!(
        *hooks.calls.lock().unwrap(),
        vec!["reconcile", "branch", "decide", "hook"]
    );
    hooks.calls.lock().unwrap().clear();
    candidate.value = json!({"x":"a".repeat(30)});
    for pattern in [r"^(a|aa)+\1b", r"^(a|aa)+(?=\1b)"] {
        hooks.calls.lock().unwrap().clear();
        candidate.schema = json!({"type":"object","properties":{"x":{"pattern":pattern}}});
        assert!(
            matches!(publisher.publish(&candidate), Err(PublicationError::Schema(OutputSchemaError::PatternMatchTimeout { path, pattern: original })) if path == "$.x" && original == pattern)
        );
        assert_eq!(*hooks.calls.lock().unwrap(), vec!["reconcile"]);
    }
}

#[test]
fn nested_publication_commits_only_after_staging_and_hook() {
    let dir = tempfile::tempdir().unwrap();
    let root = Root::open(dir.path(), false, None).unwrap();
    let hooks = Hooks {
        calls: Mutex::new(vec![]),
        fail: false,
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
        value: json!({"ok":true}),
        schema: json!({"type":"object"}),
        completion_passed: true,
        stage_path: "stage".into(),
        nested: true,
    };
    assert_eq!(
        publisher.publish(&candidate).unwrap().value,
        candidate.value
    );
    assert_eq!(
        *hooks.calls.lock().unwrap(),
        vec!["reconcile", "branch", "decide", "hook", "nested"]
    );
    assert_eq!(
        serde_json::from_slice::<Value>(&root.read_file("stage", 1024).unwrap()).unwrap(),
        candidate.value
    );
}

#[test]
fn invalid_routed_value_is_not_staged_or_committed() {
    struct InvalidRoute;
    impl RoutingDecider for InvalidRoute {
        fn decide(&self, _: &Value) -> Result<Value, PublicationError> {
            Ok(json!({"x":"invalid"}))
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let root = Root::open(dir.path(), false, None).unwrap();
    let hooks = Hooks {
        calls: Mutex::new(vec![]),
        fail: false,
    };
    let publisher = StagedPublisher {
        root: &root,
        reconciler: &hooks,
        branch_evaluator: &hooks,
        decider: &InvalidRoute,
        pre_commit: &hooks,
        committer: &hooks,
        options: ValidatorOptions::default(),
    };
    let candidate = Candidate {
        value: json!({"x":1}),
        schema: json!({"type":"object","properties":{"x":{"type":"integer"}}}),
        completion_passed: true,
        stage_path: "stage".into(),
        nested: false,
    };
    assert!(matches!(
        publisher.publish(&candidate),
        Err(PublicationError::Rejected)
    ));
    assert_eq!(*hooks.calls.lock().unwrap(), vec!["reconcile", "branch"]);
    assert!(!dir.path().join("stage").exists());
}
