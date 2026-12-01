use noko_gitexec::{
    ApprovedDestination, Isolation, TransportDisposition, TransportError, TransportPort,
    TransportSnapshot, publish, push,
};
use std::path::PathBuf;

struct Fake {
    tip: Option<String>,
    pushes: usize,
    update: bool,
    ancestor: bool,
}
impl TransportPort for Fake {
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
        Ok(self.ancestor)
    }
    fn push(
        &mut self,
        _: &Isolation,
        _: &ApprovedDestination,
        head: &str,
        expected_old: Option<&str>,
    ) -> Result<(), TransportError> {
        if self.tip.as_deref() != expected_old {
            return Err(TransportError::Process);
        }
        self.pushes += 1;
        if self.update {
            self.tip = Some(head.to_owned());
        }
        Ok(())
    }
}
fn fixture() -> (Isolation, TransportSnapshot, Fake) {
    let head = "a".repeat(40);
    let parent = "b".repeat(40);
    (
        Isolation {
            bare_repository: PathBuf::from("/isolated/repo"),
            empty_home: PathBuf::from("/isolated/home"),
            source_objects: PathBuf::from("/isolated/objects"),
            deadline_millis: 1000,
            output_limit: 4096,
        },
        TransportSnapshot {
            destination: ApprovedDestination {
                remote: "origin".into(),
                branch: "refs/heads/noko/task/example".into(),
                url: "https://example.org/repo".into(),
            },
            head: head.clone(),
            expected_head: head,
            tracking_ref: "refs/heads/noko/task/example".into(),
            behind: 0,
            parents: vec![parent.clone()],
            has_transport_override: false,
        },
        Fake {
            tip: Some(parent),
            pushes: 0,
            update: true,
            ancestor: true,
        },
    )
}
#[test]
fn synthetic_push_checks_postcondition_and_idempotence() {
    let (i, s, mut p) = fixture();
    let allowed = vec!["origin".into()];
    assert_eq!(
        push(&mut p, &i, &s, &allowed, false).map(|r| r.disposition),
        Ok(TransportDisposition::Applied)
    );
    assert_eq!(
        push(&mut p, &i, &s, &allowed, false).map(|r| r.disposition),
        Ok(TransportDisposition::AlreadyCurrent)
    );
    assert_eq!(p.pushes, 1);
    let (_, _, mut failed) = fixture();
    failed.update = false;
    assert_eq!(
        push(&mut failed, &i, &s, &allowed, false),
        Err(TransportError::PossibleEffect)
    );
}
#[test]
fn admission_and_divergence_prevent_push() {
    let (i, mut s, mut p) = fixture();
    let allowed = vec!["origin".into()];
    s.destination.url = "ext::evil".into();
    assert_eq!(
        push(&mut p, &i, &s, &allowed, false),
        Err(TransportError::Admission)
    );
    s.destination.url = "https://example.org/repo".into();
    p.tip = Some("c".repeat(40));
    assert_eq!(
        push(&mut p, &i, &s, &allowed, false),
        Err(TransportError::Diverged)
    );
    assert_eq!(p.pushes, 0);
}
#[test]
fn publish_enforces_policy_and_creation() {
    let (i, s, mut p) = fixture();
    let remotes = vec!["origin".into()];
    p.tip = None;
    assert_eq!(
        publish(&mut p, &i, &s, &remotes, &["other/*".into()], false, true),
        Err(TransportError::Admission)
    );
    let r = publish(
        &mut p,
        &i,
        &s,
        &remotes,
        &["noko/task/example".into()],
        false,
        true,
    );
    assert!(
        matches!(r, Ok(result) if result.created && result.disposition == TransportDisposition::Applied)
    );
}

#[test]
fn untracked_publish_requires_exact_creation_grant_and_remote_absence() {
    let (i, mut s, mut p) = fixture();
    s.tracking_ref.clear();
    p.tip = None;
    let remotes = vec!["origin".into()];
    assert_eq!(
        publish(
            &mut p,
            &i,
            &s,
            &remotes,
            &["noko/task/*".into()],
            false,
            true
        ),
        Err(TransportError::Admission)
    );
    let exact = vec!["noko/task/example".into()];
    assert_eq!(
        publish(&mut p, &i, &s, &remotes, &exact, false, false),
        Err(TransportError::Admission)
    );
    p.tip = Some("c".repeat(40));
    assert_eq!(
        publish(&mut p, &i, &s, &remotes, &exact, false, true),
        Err(TransportError::Diverged)
    );
    p.tip = None;
    let result = publish(&mut p, &i, &s, &remotes, &exact, false, true).unwrap();
    assert!(result.created);
    assert_eq!(p.pushes, 1);
}

#[test]
fn replay_requires_binding_and_exact_live_tip() {
    use noko_gitexec::{ReplayDisposition, TransportBinding, TransportJournal};
    let binding = TransportBinding {
        repository: "repo".into(),
        workflow_execution_id: "session".into(),
        workflow_id: "workflow".into(),
        step_id: "step".into(),
        route: "push".into(),
        chain_id: "chain".into(),
        step_execution_id: "first".into(),
        attempt: 1,
        capability_digest: "policy".into(),
        predecessors: vec![],
    };
    let journal = TransportJournal {
        schema_version: 2,
        binding: binding.clone(),
        destination_digest: "url-digest".into(),
        committed_receipt_digest: "commit-digest".into(),
        remote: "origin".into(),
        remote_ref: "refs/heads/main".into(),
        candidate: "a".repeat(40),
        expected_old: Some("b".repeat(40)),
        operation_token: "token".into(),
    };
    let mut next = binding;
    next.step_execution_id = "next".into();
    next.attempt = 2;
    next.predecessors.push("first".into());
    let mut expected = journal.clone();
    expected.binding = next.clone();
    assert!(matches!(
        journal.replay("key", &expected, Some(&journal.candidate)),
        ReplayDisposition::Replayed { .. }
    ));
    assert_eq!(
        journal.replay("key", &expected, None),
        ReplayDisposition::Ambiguous
    );
    assert!(matches!(
        journal.replay("key", &expected, journal.expected_old.as_deref()),
        ReplayDisposition::RetryWithLease { .. }
    ));
    next.workflow_execution_id = "foreign".into();
    expected.binding = next;
    assert_eq!(
        journal.replay("key", &expected, Some(&journal.candidate)),
        ReplayDisposition::BindingRejected
    );
}
