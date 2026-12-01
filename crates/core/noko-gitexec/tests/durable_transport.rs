use noko_gitexec::{
    ApprovedDestination, DurableTransportError, FinalizationStore, Isolation, TransportBinding,
    TransportDisposition, TransportError, TransportPolicy, TransportPort, TransportSnapshot,
    finalize_transport,
};

struct Remote {
    tip: Option<String>,
    fail_after: bool,
    pushes: usize,
}
impl TransportPort for Remote {
    fn approve(&mut self, _: &ApprovedDestination) -> bool {
        true
    }
    fn remote_tip(
        &mut self,
        _: &Isolation,
        _: &ApprovedDestination,
    ) -> Result<Option<String>, TransportError> {
        Ok(self.tip.clone())
    }
    fn is_ancestor(
        &mut self,
        _: &Isolation,
        _: &ApprovedDestination,
        _: &str,
        _: &str,
    ) -> Result<bool, TransportError> {
        Ok(true)
    }
    fn push(
        &mut self,
        _: &Isolation,
        _: &ApprovedDestination,
        head: &str,
        old: Option<&str>,
    ) -> Result<(), TransportError> {
        assert_eq!(self.tip.as_deref(), old);
        self.pushes += 1;
        self.tip = Some(head.to_owned());
        if self.fail_after {
            Err(TransportError::Process)
        } else {
            Ok(())
        }
    }
}
fn fixture() -> (
    tempfile::TempDir,
    Isolation,
    TransportSnapshot,
    TransportBinding,
    TransportPolicy,
) {
    let target = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target")
        .canonicalize()
        .unwrap();
    let root = tempfile::tempdir_in(target).unwrap();
    std::fs::create_dir(root.path().join("repo")).unwrap();
    let isolation = Isolation {
        bare_repository: root.path().join("bare"),
        empty_home: root.path().join("home"),
        source_objects: root.path().join("objects"),
        deadline_millis: 1000,
        output_limit: 4096,
    };
    let snapshot = TransportSnapshot {
        destination: ApprovedDestination {
            remote: "origin".into(),
            branch: "refs/heads/noko/task/x".into(),
            url: "https://example.invalid/repo".into(),
        },
        head: "b".repeat(40),
        expected_head: "b".repeat(40),
        tracking_ref: "refs/heads/noko/task/x".into(),
        behind: 0,
        parents: vec!["a".repeat(40)],
        has_transport_override: false,
    };
    let binding = TransportBinding {
        repository: "repo".into(),
        workflow_execution_id: "run".into(),
        workflow_id: "flow".into(),
        step_id: "step".into(),
        route: "push".into(),
        chain_id: "chain".into(),
        step_execution_id: "attempt1".into(),
        attempt: 1,
        capability_digest: "grant".into(),
        predecessors: vec![],
    };
    let policy = TransportPolicy {
        allowed_remotes: vec!["origin".into()],
        allowed_branches: vec!["noko/task/*".into()],
        allow_local: false,
        allow_create: true,
    };
    (root, isolation, snapshot, binding, policy)
}
fn open(root: &tempfile::TempDir) -> FinalizationStore {
    FinalizationStore::open(
        &root.path().join("store"),
        &root.path().join("repo"),
        &[root.path().join("reserved")],
    )
    .unwrap()
}
#[test]
fn unknown_effect_reopens_and_replays_without_second_push() {
    let (root, isolation, snapshot, mut binding, mut policy) = fixture();
    let mut remote = Remote {
        tip: Some("a".repeat(40)),
        fail_after: true,
        pushes: 0,
    };
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "commit-receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    binding.step_execution_id = "attempt2".into();
    binding.attempt = 2;
    binding.predecessors.push("attempt1".into());
    let result = finalize_transport(
        &open(&root),
        &mut remote,
        &isolation,
        &snapshot,
        &binding,
        "commit-receipt",
        &policy,
    )
    .unwrap();
    assert_eq!(result.replayed_from.as_deref(), Some("attempt1"));
    assert!(result.receipt.is_some());
    assert_eq!(remote.pushes, 1);
    policy.allow_create = false;
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "commit-receipt",
            &policy
        ),
        Err(DurableTransportError::Binding)
    ));
    policy.allow_create = true;
    binding.capability_digest = "drift".into();
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "commit-receipt",
            &policy
        ),
        Err(DurableTransportError::Binding)
    ));
}
#[test]
fn missing_already_current_and_publish_creation() {
    let (root, isolation, mut snapshot, mut binding, mut policy) = fixture();
    let mut remote = Remote {
        tip: None,
        fail_after: false,
        pushes: 0,
    };
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Transport(
            TransportError::MissingBranch
        ))
    ));
    remote.tip = Some(snapshot.head.clone());
    let result = finalize_transport(
        &open(&root),
        &mut remote,
        &isolation,
        &snapshot,
        &binding,
        "receipt",
        &policy,
    )
    .unwrap();
    assert_eq!(
        result.result.disposition,
        TransportDisposition::AlreadyCurrent
    );
    assert!(result.receipt.is_none());
    remote.tip = None;
    binding.route = "publish".into();
    snapshot.tracking_ref.clear();
    policy.allowed_branches = vec!["noko/task/x".into()];
    let result = finalize_transport(
        &open(&root),
        &mut remote,
        &isolation,
        &snapshot,
        &binding,
        "receipt",
        &policy,
    )
    .unwrap();
    assert!(result.result.created);
    assert_eq!(remote.pushes, 1);
}

#[test]
fn untracked_publish_rejects_drift_and_recovers_ambiguous_creation() {
    let (root, isolation, mut snapshot, mut binding, mut policy) = fixture();
    snapshot.tracking_ref.clear();
    binding.route = "publish".into();
    let mut remote = Remote {
        tip: None,
        fail_after: true,
        pushes: 0,
    };
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Transport(TransportError::Admission))
    ));
    policy.allowed_branches = vec!["noko/task/x".into()];
    binding.route = "push".into();
    let refusal_root = fixture().0;
    assert_eq!(
        finalize_transport(
            &open(&refusal_root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        )
        .unwrap()
        .result
        .disposition,
        TransportDisposition::ProvenRefusal
    );
    binding.route = "publish".into();
    remote.tip = Some("c".repeat(40));
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Transport(TransportError::Diverged))
    ));
    remote.tip = Some(snapshot.head.clone());
    let observed = finalize_transport(
        &open(&root),
        &mut remote,
        &isolation,
        &snapshot,
        &binding,
        "receipt",
        &policy,
    )
    .unwrap();
    assert_eq!(
        observed.result.disposition,
        TransportDisposition::AlreadyCurrent
    );
    assert!(observed.receipt.is_none());
    remote.tip = None;
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    policy.allowed_branches.push("other".into());
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Binding)
    ));
    policy.allowed_branches.pop();
    let replay = finalize_transport(
        &open(&root),
        &mut remote,
        &isolation,
        &snapshot,
        &binding,
        "receipt",
        &policy,
    )
    .unwrap();
    assert!(replay.result.created);
    assert_eq!(remote.pushes, 1);
}

struct UncertainRemote {
    inner: Remote,
    fail_before: bool,
    fail_query: bool,
}
impl TransportPort for UncertainRemote {
    fn approve(&mut self, destination: &ApprovedDestination) -> bool {
        self.inner.approve(destination)
    }
    fn remote_tip(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
    ) -> Result<Option<String>, TransportError> {
        if self.fail_query {
            return Err(TransportError::Process);
        }
        self.inner.remote_tip(isolation, destination)
    }
    fn is_ancestor(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
        old: &str,
        head: &str,
    ) -> Result<bool, TransportError> {
        self.inner.is_ancestor(isolation, destination, old, head)
    }
    fn push(
        &mut self,
        isolation: &Isolation,
        destination: &ApprovedDestination,
        head: &str,
        old: Option<&str>,
    ) -> Result<(), TransportError> {
        if self.fail_before {
            self.inner.pushes += 1;
            return Err(TransportError::Process);
        }
        self.inner.push(isolation, destination, head, old)
    }
}

#[test]
fn uncertain_absent_creation_retries_with_lease_and_query_failure_is_ambiguous() {
    let (root, isolation, mut snapshot, mut binding, mut policy) = fixture();
    snapshot.tracking_ref.clear();
    binding.route = "publish".into();
    policy.allowed_branches = vec!["noko/task/x".into()];
    let mut remote = UncertainRemote {
        inner: Remote {
            tip: None,
            fail_after: false,
            pushes: 0,
        },
        fail_before: true,
        fail_query: false,
    };
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    assert!(remote.inner.tip.is_none());
    binding.step_execution_id = "attempt2".into();
    binding.attempt = 2;
    binding.predecessors.push("attempt1".into());
    remote.fail_query = true;
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    assert_eq!(remote.inner.pushes, 1);
    remote.fail_query = false;
    remote.fail_before = false;
    let result = finalize_transport(
        &open(&root),
        &mut remote,
        &isolation,
        &snapshot,
        &binding,
        "receipt",
        &policy,
    )
    .unwrap();
    assert!(result.result.created);
    assert_eq!(remote.inner.pushes, 2);
}

#[test]
fn untracked_refusal_proof_is_reused_and_fences_changed_binding() {
    let (root, isolation, mut snapshot, binding, policy) = fixture();
    snapshot.tracking_ref.clear();
    let mut remote = Remote {
        tip: None,
        fail_after: false,
        pushes: 0,
    };
    for _ in 0..2 {
        let result = finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy,
        )
        .unwrap();
        assert_eq!(
            result.result.disposition,
            TransportDisposition::ProvenRefusal
        );
    }
    snapshot.tracking_ref = "refs/heads/noko/task/x".into();
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Binding)
    ));
    assert_eq!(remote.pushes, 0);
}

#[test]
fn untracked_refusal_cannot_discharge_uncertain_dispatch() {
    let (root, isolation, mut snapshot, mut binding, policy) = fixture();
    let mut remote = Remote {
        tip: Some("a".repeat(40)),
        fail_after: true,
        pushes: 0,
    };
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    snapshot.tracking_ref.clear();
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    binding.step_execution_id = "attempt2".into();
    binding.attempt = 2;
    binding.predecessors.push("attempt1".into());
    assert!(matches!(
        finalize_transport(
            &open(&root),
            &mut remote,
            &isolation,
            &snapshot,
            &binding,
            "receipt",
            &policy
        ),
        Err(DurableTransportError::Ambiguous)
    ));
    assert_eq!(remote.pushes, 1);
}
