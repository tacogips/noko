//! Policy-level coordination for results and independent message retention.
use crate::{
    config::CategoryPolicy,
    exec_lock::SessionExecutionLockRegistry,
    executor::{
        RetentionExecutionError, RetentionReport, RetentionRun, SecondaryCleanup, run_retention,
        run_retention_preserving_messages,
    },
    executor_family::{FamilyAdapters, FamilyContext},
    family::{ByteKind, FamilyPolicy, Scope},
};
use std::collections::BTreeSet;

/// Inputs for a policy run. Absent messages policy means messages follow results.
pub struct PolicyRetentionRun<'a> {
    pub registry: &'a SessionExecutionLockRegistry,
    pub results: Option<&'a CategoryPolicy>,
    pub messages: Option<&'a CategoryPolicy>,
    pub family_limit: usize,
    pub context: &'a FamilyContext<'a>,
    pub adapters: &'a FamilyAdapters<'a>,
    pub now: i64,
    pub dry_run: bool,
}

/// Results and independent message category reports.
#[derive(Debug, Default)]
pub struct PolicyRetentionReport {
    pub results: Option<RetentionReport>,
    pub messages: Option<RetentionReport>,
}

fn family_policy(category: &CategoryPolicy, kind: ByteKind, limit: usize) -> Option<FamilyPolicy> {
    if category.keep_forever
        || (category.max_age_days.is_none() && category.max_total_bytes.is_none())
    {
        return None;
    }
    let scope = match kind {
        ByteKind::Results => Scope::AllExcept(category.keep_workflow_ids.clone()),
        ByteKind::Messages => Scope::AllExcept(BTreeSet::new()),
    };
    Some(FamilyPolicy {
        max_age_seconds: category.max_age_days.map(|days| u64::from(days) * 86_400),
        max_bytes: category.max_total_bytes,
        family_limit: limit,
        scope,
        byte_kind: kind,
    })
}

/// Run the configured categories and return a separate report for each active policy.
pub fn run_policy(
    input: &PolicyRetentionRun<'_>,
    cleanup: &impl SecondaryCleanup,
) -> Result<PolicyRetentionReport, RetentionExecutionError> {
    if input.family_limit == 0
        || [input.results, input.messages]
            .into_iter()
            .flatten()
            .any(|p| {
                p.max_age_days
                    .is_some_and(|days| !(1..=36_500).contains(&days))
                    || p.max_total_bytes
                        .is_some_and(|bytes| !(1..=(1_u64 << 50)).contains(&bytes))
            })
        || input
            .messages
            .is_some_and(|p| !p.keep_workflow_ids.is_empty())
    {
        return Err(RetentionExecutionError::InvalidPolicyOrMetadata);
    }
    let results = input
        .results
        .and_then(|p| family_policy(p, ByteKind::Results, input.family_limit));
    let messages = input
        .messages
        .and_then(|p| family_policy(p, ByteKind::Messages, input.family_limit));
    let run_category = |policy: &FamilyPolicy, preserve: bool| {
        let run = RetentionRun {
            registry: input.registry,
            policy,
            context: input.context,
            adapters: input.adapters,
            now: input.now,
            dry_run: input.dry_run,
        };
        if preserve {
            run_retention_preserving_messages(&run, cleanup)
        } else {
            run_retention(&run, cleanup)
        }
    };
    Ok(PolicyRetentionReport {
        results: results
            .as_ref()
            .map(|p| run_category(p, input.messages.is_some()))
            .transpose()?,
        messages: messages
            .as_ref()
            .map(|p| run_category(p, false))
            .transpose()?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn independent_messages_use_unrestricted_scope_and_separate_limits() {
        let mut category = CategoryPolicy {
            max_age_days: Some(2),
            max_total_bytes: Some(17),
            ..CategoryPolicy::default()
        };
        category.keep_workflow_ids.insert("kept".into());
        let messages = family_policy(&category, ByteKind::Messages, 4).unwrap();
        assert_eq!(messages.max_age_seconds, Some(172_800));
        assert_eq!(messages.max_bytes, Some(17));
        assert_eq!(messages.family_limit, 4);
        assert!(matches!(messages.scope, Scope::AllExcept(ref ids) if ids.is_empty()));
        let results = family_policy(&category, ByteKind::Results, 4).unwrap();
        assert!(matches!(results.scope, Scope::AllExcept(ref ids) if ids.contains("kept")));
    }

    #[test]
    fn forever_or_unbounded_category_is_inactive() {
        assert!(family_policy(&CategoryPolicy::default(), ByteKind::Messages, 1).is_none());
        let category = CategoryPolicy {
            keep_forever: true,
            max_total_bytes: Some(1),
            ..CategoryPolicy::default()
        };
        assert!(family_policy(&category, ByteKind::Messages, 1).is_none());
    }
}
