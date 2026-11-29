#![forbid(unsafe_code)]

use std::collections::HashSet;

use noko_plugin_s3_core::Operation;
use serde::{Deserialize, Serialize};

/// A principal's permission for a bucket and optional object key prefix.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct Grant {
    pub principal: String,
    pub operation: Operation,
    pub bucket: String,
    pub key_prefix: Option<String>,
}

#[derive(Clone, Debug, thiserror::Error, PartialEq, Eq)]
pub enum AuthorizationError {
    #[error("too many authorization grants")]
    TooManyGrants,
    #[error("too many authorization principals")]
    TooManyPrincipals,
}

/// A policy denies every request unless a matching grant exists.
#[derive(Clone, Debug, Default)]
pub struct AuthorizationPolicy {
    grants: Vec<Grant>,
}

impl AuthorizationPolicy {
    pub fn new(grants: Vec<Grant>) -> Result<Self, AuthorizationError> {
        if grants.len() > 100_000 {
            return Err(AuthorizationError::TooManyGrants);
        }
        if grants
            .iter()
            .map(|g| &g.principal)
            .collect::<HashSet<_>>()
            .len()
            > 10_000
        {
            return Err(AuthorizationError::TooManyPrincipals);
        }
        Ok(Self { grants })
    }

    /// For list operations, `key` is the requested prefix, not an individual result.
    #[must_use]
    pub fn authorize(
        &self,
        principal: &str,
        operation: Operation,
        bucket: &str,
        key: Option<&str>,
    ) -> bool {
        self.grants.iter().any(|grant| {
            grant.principal == principal
                && grant.operation == operation
                && grant.bucket == bucket
                && match &grant.key_prefix {
                    None => true,
                    Some(prefix) => key.is_some_and(|value| value.starts_with(prefix)),
                }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn empty_policy_denies_all(principal in ".*", bucket in ".*", key in ".*") {
            prop_assert!(!AuthorizationPolicy::default().authorize(&principal, Operation::GetObject, &bucket, Some(&key)));
        }
    }

    #[test]
    fn list_prefix_must_be_contained() {
        let policy = AuthorizationPolicy::new(vec![Grant {
            principal: "p".into(),
            operation: Operation::ListObjectsV2,
            bucket: "b".into(),
            key_prefix: Some("private/".into()),
        }])
        .unwrap();
        assert!(policy.authorize("p", Operation::ListObjectsV2, "b", Some("private/child")));
        assert!(!policy.authorize("p", Operation::ListObjectsV2, "b", Some("private")));
        assert!(!policy.authorize("p", Operation::ListObjectsV2, "b", None));
    }
}
