//! Journal-first mutation execution with one physical dispatch.
use std::future::Future;

use crate::{AccountMode, MutationPlan, RiskLevel, TermKind, authorize_spend, classify_risk};
use noko_plugin_meta_journal::{
    BrokeredJournal, DurableJournal, JournalError, JournalEvent, MutationState, ReconcileVerdict,
};

/// An execution error. An unknown outcome must be reconciled before resending.
#[derive(Debug, thiserror::Error)]
pub enum ApplyError {
    #[error("plan or mutation policy denied")]
    PolicyDenied,
    #[error("journal error: {0}")]
    Journal(#[from] JournalError),
}

/// Parameters that must be confirmed before dispatch.
pub struct Confirmation<'a> {
    pub account: &'a str,
    pub now: u64,
    pub terms: &'a [TermKind],
    pub account_mode: AccountMode,
    pub liability_cents: u64,
    pub permits_safe_retry: bool,
}

/// Apply a prepared plan. `send_once` must execute exactly one POST and refuse
/// redirects. An error from it is treated as an ambiguous outcome.
pub async fn apply<F, Fut>(
    journal: &DurableJournal,
    plan: &MutationPlan,
    confirmation: &Confirmation<'_>,
    send_once: F,
) -> Result<MutationState, ApplyError>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = Result<u16, crate::TransportError>>,
{
    let risk = classify_risk(confirmation.terms);
    if !plan.is_valid(confirmation.account, confirmation.now)
        || risk == RiskLevel::Denied
        || (risk == RiskLevel::Spend
            && !authorize_spend(confirmation.account_mode, confirmation.liability_cents))
    {
        return Err(ApplyError::PolicyDenied);
    }
    journal.advance(&plan.digest, JournalEvent::BeginSend)?;
    let event = match send_once().await {
        Ok(200..=299) => JournalEvent::HttpSuccess,
        Ok(400..=499) if confirmation.permits_safe_retry => JournalEvent::HttpSafeFailure,
        _ => JournalEvent::Ambiguous,
    };
    Ok(journal.advance(&plan.digest, event)?)
}

mod sealed {
    pub trait Sealed {}
}

impl sealed::Sealed for BrokeredJournal {}

/// Journal operations authenticated by a trusted head.
///
/// This trait is sealed: only implementations provided by this crate can
/// authenticate a journal for the brokered mutation pipeline.
#[allow(async_fn_in_trait)]
pub trait TrustedJournal: sealed::Sealed {
    /// Prepare an operation.
    async fn prepare(&self, journal: &DurableJournal, identity: &str) -> Result<(), JournalError>;
    /// Read an authenticated operation state.
    async fn state(
        &self,
        journal: &DurableJournal,
        identity: &str,
    ) -> Result<MutationState, JournalError>;
    /// Advance an authenticated operation state.
    async fn advance(
        &self,
        journal: &DurableJournal,
        identity: &str,
        event: JournalEvent,
    ) -> Result<MutationState, JournalError>;
}

impl TrustedJournal for BrokeredJournal {
    async fn prepare(&self, journal: &DurableJournal, identity: &str) -> Result<(), JournalError> {
        self.prepare(journal, identity).await
    }
    async fn state(
        &self,
        journal: &DurableJournal,
        identity: &str,
    ) -> Result<MutationState, JournalError> {
        self.state(journal, identity).await
    }
    async fn advance(
        &self,
        journal: &DurableJournal,
        identity: &str,
        event: JournalEvent,
    ) -> Result<MutationState, JournalError> {
        self.advance(journal, identity, event).await
    }
}

/// Apply using the authenticated trusted head. A failed broker transition never dispatches.
/// Confirmation terms and retry permission must come from a trusted descriptor.
pub async fn apply_brokered<F, Fut>(
    broker: &impl TrustedJournal,
    journal: &DurableJournal,
    plan: &MutationPlan,
    confirmation: &Confirmation<'_>,
    send_once: F,
) -> Result<MutationState, ApplyError>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = Result<u16, crate::TransportError>>,
{
    let risk = classify_risk(confirmation.terms);
    if !plan.is_valid(confirmation.account, confirmation.now)
        || crate::classify_paused_body(plan.payload.as_bytes()) == RiskLevel::Denied
        || risk == RiskLevel::Denied
        || (risk == RiskLevel::Spend
            && !authorize_spend(confirmation.account_mode, confirmation.liability_cents))
    {
        return Err(ApplyError::PolicyDenied);
    }
    broker
        .advance(journal, &plan.digest, JournalEvent::BeginSend)
        .await?;
    let event = match send_once().await {
        Ok(200..=299) => JournalEvent::HttpSuccess,
        Ok(400..=499) if confirmation.permits_safe_retry => JournalEvent::HttpSafeFailure,
        _ => JournalEvent::Ambiguous,
    };
    Ok(broker.advance(journal, &plan.digest, event).await?)
}

/// Reconcile only against journal state authenticated by the broker.
pub async fn reconcile_brokered(
    broker: &impl TrustedJournal,
    journal: &DurableJournal,
    plan: &MutationPlan,
    verdict: ReconcileVerdict,
) -> Result<MutationState, JournalError> {
    if matches!(
        verdict,
        ReconcileVerdict::Pending | ReconcileVerdict::Unavailable
    ) {
        return match broker.state(journal, &plan.digest).await? {
            MutationState::OutcomeUnknown => Ok(MutationState::OutcomeUnknown),
            _ => Err(JournalError::InvalidTransition),
        };
    }
    broker
        .advance(journal, &plan.digest, JournalEvent::Reconcile(verdict))
        .await
}

/// Mark an interrupted dispatch unknown while updating the trusted head.
pub async fn recover_in_flight_brokered(
    broker: &impl TrustedJournal,
    journal: &DurableJournal,
    plan: &MutationPlan,
) -> Result<MutationState, JournalError> {
    broker
        .advance(journal, &plan.digest, JournalEvent::Ambiguous)
        .await
}

/// Mark an interrupted in-flight dispatch as unknown before reconciliation.
/// This never resends the mutation or assumes that the provider had no effect.
pub fn recover_in_flight(
    journal: &DurableJournal,
    plan: &MutationPlan,
) -> Result<MutationState, JournalError> {
    journal.advance(&plan.digest, JournalEvent::Ambiguous)
}

/// Reconcile an unknown result. Pending and unavailable do not change state.
pub fn reconcile(
    journal: &DurableJournal,
    plan: &MutationPlan,
    verdict: ReconcileVerdict,
) -> Result<MutationState, JournalError> {
    if matches!(
        verdict,
        ReconcileVerdict::Pending | ReconcileVerdict::Unavailable
    ) {
        return match journal.state(&plan.digest)? {
            MutationState::OutcomeUnknown => Ok(MutationState::OutcomeUnknown),
            _ => Err(JournalError::InvalidTransition),
        };
    }
    journal.advance(&plan.digest, JournalEvent::Reconcile(verdict))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct FakeBroker;
    impl sealed::Sealed for FakeBroker {}
    impl TrustedJournal for FakeBroker {
        async fn prepare(&self, j: &DurableJournal, id: &str) -> Result<(), JournalError> {
            j.prepare(id)
        }
        async fn state(&self, j: &DurableJournal, id: &str) -> Result<MutationState, JournalError> {
            j.state(id)
        }
        async fn advance(
            &self,
            j: &DurableJournal,
            id: &str,
            e: JournalEvent,
        ) -> Result<MutationState, JournalError> {
            j.advance(id, e)
        }
    }
    fn setup() -> (tempfile::TempDir, DurableJournal, MutationPlan) {
        let dir = tempfile::tempdir().unwrap();
        let journal = DurableJournal::open(&dir.path().join("journal")).unwrap();
        let plan = MutationPlan::new("acct".into(), "create".into(), "{}".into(), 10);
        journal.prepare(&plan.digest).unwrap();
        (dir, journal, plan)
    }
    fn confirm() -> Confirmation<'static> {
        Confirmation {
            account: "acct",
            now: 10,
            terms: &[],
            account_mode: AccountMode::Unverified,
            liability_cents: 0,
            permits_safe_retry: false,
        }
    }
    #[tokio::test]
    async fn successful_apply_posts_once_to_mock_graph() {
        use noko_plugin_meta_core::{ApiVersion, GraphPath};
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{body_bytes, method, path},
        };

        let server = MockServer::start().await;
        let body = br#"{"status":"PAUSED"}"#.to_vec();
        Mock::given(method("POST"))
            .and(path("/v25.0/act_1/campaigns"))
            .and(body_bytes(body.clone()))
            .respond_with(ResponseTemplate::new(200))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let journal = DurableJournal::open(&dir.path().join("journal")).unwrap();
        let plan = MutationPlan::new(
            "acct".into(),
            "act_1/campaigns".into(),
            String::from_utf8(body.clone()).unwrap(),
            10,
        );
        journal.prepare(&plan.digest).unwrap();
        let version = ApiVersion::parse("v25.0").unwrap();
        let graph_path = GraphPath::parse(&plan.operation).unwrap();
        let state = apply_brokered(&FakeBroker, &journal, &plan, &confirm(), || async {
            crate::transport::post_once_at(
                &server.uri(),
                &version,
                &graph_path,
                "fixture-token",
                body,
            )
            .await
        })
        .await
        .unwrap();
        assert_eq!(state, MutationState::Succeeded);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }

    #[tokio::test]
    async fn broker_failure_prevents_physical_dispatch() {
        let (dir, journal, mut plan) = setup();
        plan.payload = r#"{"status":"PAUSED"}"#.into();
        plan = MutationPlan::new(
            plan.ad_account,
            plan.operation,
            plan.payload,
            plan.created_at,
        );
        journal.prepare(&plan.digest).unwrap();
        let broker = BrokeredJournal::new(&dir.path().join("missing.sock"), 1);
        let count = AtomicUsize::new(0);
        assert!(
            apply_brokered(&broker, &journal, &plan, &confirm(), || async {
                count.fetch_add(1, Ordering::SeqCst);
                Ok(200)
            })
            .await
            .is_err()
        );
        assert_eq!(count.load(Ordering::SeqCst), 0);
        assert_eq!(
            journal.state(&plan.digest).unwrap(),
            MutationState::Prepared
        );
    }
    #[tokio::test]
    async fn unavailable_broker_does_not_recover_or_reconcile() {
        let (dir, journal, plan) = setup();
        journal
            .advance(&plan.digest, JournalEvent::BeginSend)
            .unwrap();
        let broker = BrokeredJournal::new(&dir.path().join("missing.sock"), 1);
        assert!(
            recover_in_flight_brokered(&broker, &journal, &plan)
                .await
                .is_err()
        );
        assert_eq!(
            journal.state(&plan.digest).unwrap(),
            MutationState::InFlight
        );
        assert!(
            reconcile_brokered(&broker, &journal, &plan, ReconcileVerdict::VerifiedNoEffect)
                .await
                .is_err()
        );
        assert_eq!(
            journal.state(&plan.digest).unwrap(),
            MutationState::InFlight
        );
    }
    #[tokio::test]
    async fn redirects_are_unknown_and_never_automatically_retried() {
        for status in [307, 308] {
            let (_dir, journal, plan) = setup();
            let count = AtomicUsize::new(0);
            let state = apply(&journal, &plan, &confirm(), || async {
                count.fetch_add(1, Ordering::SeqCst);
                Ok(status)
            })
            .await
            .unwrap();
            assert_eq!(state, MutationState::OutcomeUnknown);
            assert_eq!(count.load(Ordering::SeqCst), 1);
            assert_eq!(
                reconcile(&journal, &plan, ReconcileVerdict::Pending).unwrap(),
                MutationState::OutcomeUnknown
            );
            assert_eq!(
                reconcile(&journal, &plan, ReconcileVerdict::VerifiedNoEffect).unwrap(),
                MutationState::FailedSafeToRetry
            );
        }
    }
    #[tokio::test]
    async fn policy_denial_precedes_dispatch_and_state_transition() {
        let (_dir, journal, plan) = setup();
        let mut c = confirm();
        c.account = "wrong";
        let count = AtomicUsize::new(0);
        assert!(matches!(
            apply(&journal, &plan, &c, || async {
                count.fetch_add(1, Ordering::SeqCst);
                Ok(200)
            })
            .await,
            Err(ApplyError::PolicyDenied)
        ));
        assert_eq!(count.load(Ordering::SeqCst), 0);
        assert_eq!(
            journal.state(&plan.digest).unwrap(),
            MutationState::Prepared
        );
    }
    #[test]
    fn interrupted_send_is_recovered_as_unknown() {
        let (_dir, journal, plan) = setup();
        journal
            .advance(&plan.digest, JournalEvent::BeginSend)
            .unwrap();
        assert_eq!(
            recover_in_flight(&journal, &plan).unwrap(),
            MutationState::OutcomeUnknown
        );
        assert_eq!(
            reconcile(&journal, &plan, ReconcileVerdict::Unavailable).unwrap(),
            MutationState::OutcomeUnknown
        );
    }
    #[tokio::test]
    async fn success_is_terminal_and_inflight_precedes_send() {
        let (_dir, journal, plan) = setup();
        let state = apply(&journal, &plan, &confirm(), || async {
            assert_eq!(
                journal.state(&plan.digest).unwrap(),
                MutationState::InFlight
            );
            Ok(200)
        })
        .await
        .unwrap();
        assert_eq!(state, MutationState::Succeeded);
        assert!(
            apply(&journal, &plan, &confirm(), || async {
                panic!("must not dispatch")
            })
            .await
            .is_err()
        );
    }
}
