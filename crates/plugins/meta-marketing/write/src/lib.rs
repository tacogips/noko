#![forbid(unsafe_code)]

mod pipeline;
mod plan;
mod transport;
pub mod upload;
pub use pipeline::{
    ApplyError, Confirmation, TrustedJournal, apply, apply_brokered, reconcile, reconcile_brokered,
    recover_in_flight, recover_in_flight_brokered,
};
pub use plan::MutationPlan;
pub use transport::{TransportError, post_once};

/// Classification of a mutation term.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TermKind {
    Benign,
    HighImpact,
    Spend,
    Denied,
}

/// Risk level after all mutation terms have been evaluated.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RiskLevel {
    Low,
    HighImpact,
    Spend,
    Denied,
}

/// Classify terms in descending order of risk.
#[must_use]
pub fn classify_risk(terms: &[TermKind]) -> RiskLevel {
    if terms.contains(&TermKind::Denied) {
        RiskLevel::Denied
    } else if terms.contains(&TermKind::Spend) {
        RiskLevel::Spend
    } else if terms.contains(&TermKind::HighImpact) {
        RiskLevel::HighImpact
    } else {
        RiskLevel::Low
    }
}

/// Conservatively classify the only currently supported mutation body.
/// Unknown fields, nested content, duplicate keys and non-PAUSED status are denied.
/// This narrow classifier does not replace the full catalog mutation policy.
#[must_use]
pub fn classify_paused_body(body: &[u8]) -> RiskLevel {
    if noko_plugin_meta_core::validate_json(body).is_err() {
        return RiskLevel::Denied;
    }
    let Ok(serde_json::Value::Object(object)) = serde_json::from_slice(body) else {
        return RiskLevel::Denied;
    };
    if object.len() == 1
        && object.get("status").and_then(serde_json::Value::as_str) == Some("PAUSED")
    {
        RiskLevel::HighImpact
    } else {
        RiskLevel::Denied
    }
}

/// The verified billing status of an account.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AccountMode {
    VerifiedNonBillableTest,
    Billable,
    Unverified,
}

/// Spend is permitted only for a verified non-billable account with zero liability.
#[must_use]
pub fn authorize_spend(mode: AccountMode, liability_cents: u64) -> bool {
    mode == AccountMode::VerifiedNonBillableTest && liability_cents == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn denied_term_dominates(kinds in proptest::collection::vec(0_u8..4, 0..100), index in 0_usize..100) {
            let mut terms: Vec<_> = kinds.into_iter().map(|k| match k {
                0 => TermKind::Benign, 1 => TermKind::HighImpact,
                2 => TermKind::Spend, _ => TermKind::Denied,
            }).collect();
            let position = index.min(terms.len());
            terms.insert(position, TermKind::Denied);
            prop_assert_eq!(classify_risk(&terms), RiskLevel::Denied);
        }

        #[test]
        fn spend_requires_verified_zero(mode in 0_u8..3, liability in any::<u64>()) {
            let mode = match mode { 0 => AccountMode::VerifiedNonBillableTest, 1 => AccountMode::Billable, _ => AccountMode::Unverified };
            prop_assert_eq!(authorize_spend(mode, liability), mode == AccountMode::VerifiedNonBillableTest && liability == 0);
        }
    }

    #[test]
    fn paused_only_classifier_fails_closed() {
        assert_eq!(
            classify_paused_body(br#"{"status":"PAUSED"}"#),
            RiskLevel::HighImpact
        );
        for body in [
            br#"{"status":"ACTIVE"}"#.as_slice(),
            br#"{"status":"PAUSED","budget":1}"#,
            br#"{"status":"PAUSED","status":"PAUSED"}"#,
            br#"{}"#,
            br#"null"#,
        ] {
            assert_eq!(classify_paused_body(body), RiskLevel::Denied);
        }
    }

    #[test]
    fn zero_liability_for_each_mode() {
        assert!(authorize_spend(AccountMode::VerifiedNonBillableTest, 0));
        assert!(!authorize_spend(AccountMode::Billable, 0));
        assert!(!authorize_spend(AccountMode::Unverified, 0));
    }
}
