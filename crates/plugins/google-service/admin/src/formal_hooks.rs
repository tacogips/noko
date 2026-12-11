//! Feature-gated access to billing plan verification and replay protection.

use std::path::Path;

use super::{BillingError, BillingPlan};

/// Verify a signed plan using the production verifier.
pub fn verify_plan(plan: &BillingPlan, key: &[u8], now: u64) -> Result<(), BillingError> {
    super::verify_plan(plan, key, now)
}

/// Consume a plan using the production replay store.
pub fn consume_plan(plan: &BillingPlan, replay_dir: &Path) -> Result<(), BillingError> {
    super::consume_plan(plan, replay_dir)
}
