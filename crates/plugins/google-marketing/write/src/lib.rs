#![forbid(unsafe_code)]

pub mod admob;
pub mod campaign;

use noko_plugin_gmarketing_core::{Action, MAX_CAMPAIGN_BUDGET_MICROS, PolicyError};

/// Check budget and confirmation before preparing a campaign mutation.
pub fn check_campaign(
    action: Action,
    budget_micros: u64,
    customer: &str,
    confirmation: Option<&str>,
) -> Result<(), PolicyError> {
    if budget_micros > MAX_CAMPAIGN_BUDGET_MICROS {
        return Err(PolicyError::BudgetExceeded);
    }
    if action == Action::Apply && confirmation != Some(customer) {
        return Err(PolicyError::CustomerConfirmation);
    }
    Ok(())
}

/// AdMob native ad-unit creation supports planning only.
pub fn check_admob_action(action: Action) -> Result<(), PolicyError> {
    if action == Action::Plan {
        Ok(())
    } else {
        Err(PolicyError::UnsupportedAction)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn campaign_cap_and_confirmation_are_enforced() {
        assert!(check_campaign(Action::Apply, 500_000_000, "123", Some("123")).is_ok());
        assert_eq!(
            check_campaign(Action::Apply, 500_000_001, "123", Some("123")),
            Err(PolicyError::BudgetExceeded)
        );
        assert_eq!(
            check_campaign(Action::Apply, 1, "123", Some("456")),
            Err(PolicyError::CustomerConfirmation)
        );
    }
    #[test]
    fn admob_is_plan_only() {
        assert!(check_admob_action(Action::Plan).is_ok());
        assert!(check_admob_action(Action::Validate).is_err());
        assert!(check_admob_action(Action::Apply).is_err());
    }
}
