use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};

/// Offline description of a proposed mutation.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MutationPlan {
    pub schema: u8,
    pub ad_account: String,
    pub operation: String,
    pub payload: String,
    pub created_at: u64,
    pub digest: String,
}

impl MutationPlan {
    /// Create a plan bound to its exact account, operation, payload, and timestamp.
    #[must_use]
    pub fn new(ad_account: String, operation: String, payload: String, created_at: u64) -> Self {
        let digest = plan_digest(&ad_account, &operation, &payload, created_at);
        Self {
            schema: 5,
            ad_account,
            operation,
            payload,
            created_at,
            digest,
        }
    }

    /// Validate account confirmation, bounded age, and the saved digest.
    #[must_use]
    pub fn is_valid(&self, confirmation: &str, now: u64) -> bool {
        self.schema == 5
            && !self.ad_account.is_empty()
            && !self.operation.is_empty()
            && self.ad_account == confirmation
            && now
                .checked_sub(self.created_at)
                .is_some_and(|age| age <= 900)
            && self.digest
                == plan_digest(
                    &self.ad_account,
                    &self.operation,
                    &self.payload,
                    self.created_at,
                )
    }
}

fn plan_digest(account: &str, operation: &str, payload: &str, created_at: u64) -> String {
    // Hash each field first so a literal pipe in a field cannot change boundaries.
    fn field(value: &str) -> String {
        digest(&SHA256, value.as_bytes())
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }
    let joined = format!(
        "{}|{}|{}|{created_at}",
        field(account),
        field(operation),
        field(payload)
    );
    field(&joined)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expiration_confirmation_and_tampering_are_rejected() {
        let mut plan = MutationPlan::new("acct".into(), "create".into(), "{}".into(), 100);
        assert!(plan.is_valid("acct", 1000));
        assert!(!plan.is_valid("acct", 1001));
        assert!(!plan.is_valid("other", 100));
        assert!(!plan.is_valid("acct", 99));
        plan.payload = "{\"amount\":1}".into();
        assert!(!plan.is_valid("acct", 100));
    }
}
