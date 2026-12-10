#![forbid(unsafe_code)]

mod brokered;
mod durable;
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
pub use brokered::BrokeredJournal;
pub use durable::{DurableJournal, JournalError};

/// Persisted mutation status. A successful mutation is terminal.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum MutationState {
    Prepared,
    InFlight,
    Succeeded,
    OutcomeUnknown,
    FailedSafeToRetry,
}

/// Evidence used to resolve an ambiguous mutation outcome.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum ReconcileVerdict {
    VerifiedEffect,
    VerifiedNoEffect,
    Pending,
    Unavailable,
}

/// An event supplied to the mutation state machine.
#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
pub enum JournalEvent {
    BeginSend,
    HttpSuccess,
    HttpSafeFailure,
    Ambiguous,
    Reconcile(ReconcileVerdict),
}

/// Apply the formal state transition; unexpected events leave state unchanged.
#[must_use]
pub fn transition(state: MutationState, event: JournalEvent) -> MutationState {
    use JournalEvent as E;
    use MutationState as S;
    match (state, event) {
        (S::Prepared | S::FailedSafeToRetry, E::BeginSend) => S::InFlight,
        (S::InFlight, E::HttpSuccess) => S::Succeeded,
        (S::InFlight, E::HttpSafeFailure) => S::FailedSafeToRetry,
        (S::InFlight, E::Ambiguous) => S::OutcomeUnknown,
        (S::OutcomeUnknown, E::Reconcile(ReconcileVerdict::VerifiedEffect)) => S::Succeeded,
        (S::OutcomeUnknown, E::Reconcile(ReconcileVerdict::VerifiedNoEffect)) => {
            S::FailedSafeToRetry
        }
        _ => state,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn event(n: u8) -> JournalEvent {
        match n % 8 {
            0 => JournalEvent::BeginSend,
            1 => JournalEvent::HttpSuccess,
            2 => JournalEvent::HttpSafeFailure,
            3 => JournalEvent::Ambiguous,
            4 => JournalEvent::Reconcile(ReconcileVerdict::VerifiedEffect),
            5 => JournalEvent::Reconcile(ReconcileVerdict::VerifiedNoEffect),
            6 => JournalEvent::Reconcile(ReconcileVerdict::Pending),
            _ => JournalEvent::Reconcile(ReconcileVerdict::Unavailable),
        }
    }

    proptest! {
        #[test]
        fn success_is_terminal(n in any::<u8>()) {
            prop_assert_eq!(transition(MutationState::Succeeded, event(n)), MutationState::Succeeded);
        }

        #[test]
        fn unknown_exits_only_for_verified_evidence(n in any::<u8>()) {
            let e = event(n);
            let next = transition(MutationState::OutcomeUnknown, e);
            if next != MutationState::OutcomeUnknown {
                prop_assert!(matches!(e, JournalEvent::Reconcile(ReconcileVerdict::VerifiedEffect | ReconcileVerdict::VerifiedNoEffect)));
            }
        }
    }

    #[test]
    fn pending_and_unavailable_preserve_unknown() {
        for verdict in [ReconcileVerdict::Pending, ReconcileVerdict::Unavailable] {
            assert_eq!(
                transition(
                    MutationState::OutcomeUnknown,
                    JournalEvent::Reconcile(verdict)
                ),
                MutationState::OutcomeUnknown
            );
        }
    }
}
