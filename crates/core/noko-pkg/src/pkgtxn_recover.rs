//! Pure recovery classification: inspect every target before making any mutation.
use crate::pkgtxn::{self, JournalError, Phase, Record, Target};
use std::collections::HashSet;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Recovery {
    RollForward,
    RollBack(Vec<RollbackAction>),
}
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RollbackAction {
    None,
    Vacate,
    Restore,
    VacateThenRestore,
}

/// A no-follow observation: `None` means absent; unsafe or unreadable entries must be rejected by the caller.
#[derive(Debug)]
pub(crate) struct Observation {
    pub live: Option<String>,
    pub backup: Option<String>,
}

fn rollback(target: &Target, observed: &Observation) -> Result<RollbackAction, JournalError> {
    let before = target.before_digest.as_deref();
    let after = target.after_digest.as_deref();
    let live = observed.live.as_deref();
    let backup = observed.backup.as_deref();
    match (before, after, live, backup) {
        (None, Some(_), None, None) => Ok(RollbackAction::None),
        (None, Some(a), Some(l), None) if a == l => Ok(RollbackAction::Vacate),
        (Some(b), _, Some(l), None) if b == l => Ok(RollbackAction::None),
        (Some(b), _, None, Some(k)) if b == k => Ok(RollbackAction::Restore),
        (Some(b), Some(a), Some(l), Some(k)) if b == k && a == l => {
            Ok(RollbackAction::VacateThenRestore)
        }
        _ => Err(JournalError::Invalid("unreachable target state")),
    }
}

/// Classify the transaction against the observed lock state and ordered targets.
///
/// The caller supplies `None` only after confirming absence. Unreadable or
/// malformed lockfiles are rejected before recovery classification.
pub(crate) fn classify(
    record: &Record,
    authorized: &HashSet<String>,
    lock_digest: Option<&str>,
    targets: &[Observation],
) -> Result<Recovery, JournalError> {
    pkgtxn::validate(record, authorized)?;
    if targets.len() != record.targets.len() {
        return Err(JournalError::Invalid("target observation count"));
    }
    let before = record.before_lock_digest.as_deref();
    let after = Some(record.after_lock_digest.as_str());
    let forward = match record.phase {
        Phase::Preparing | Phase::ApplyingTrees if lock_digest == before => false,
        Phase::CommittingLock if record.lock_changed && lock_digest == before => false,
        Phase::CommittingLock if record.lock_changed && lock_digest == after => true,
        Phase::SyncingDb if record.db_sync_intent.is_some() && lock_digest == after => true,
        Phase::Committed if lock_digest == after => true,
        _ => return Err(JournalError::Invalid("unexpected lock state")),
    };
    if forward {
        for (target, observed) in record.targets.iter().zip(targets) {
            if observed.live.as_deref() != target.after_digest.as_deref()
                || observed
                    .backup
                    .as_ref()
                    .is_some_and(|digest| Some(digest) != target.before_digest.as_ref())
            {
                return Err(JournalError::Invalid("unreachable committed target"));
            }
        }
        Ok(Recovery::RollForward)
    } else {
        let actions = record
            .targets
            .iter()
            .zip(targets)
            .map(|(t, o)| rollback(t, o))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(Recovery::RollBack(actions))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pkgtxn::tests::fixture;
    #[test]
    fn overwrite_and_retry_boundaries() {
        let (r, allowed) = fixture();
        let b = r.targets[0].before_digest.clone();
        let a = r.targets[0].after_digest.clone();
        for (live, backup, expected) in [
            (a.clone(), b.clone(), RollbackAction::VacateThenRestore),
            (None, b.clone(), RollbackAction::Restore),
            (b.clone(), None, RollbackAction::None),
        ] {
            assert_eq!(
                classify(
                    &r,
                    &allowed,
                    r.before_lock_digest.as_deref(),
                    &[Observation { live, backup }]
                )
                .unwrap(),
                Recovery::RollBack(vec![expected])
            );
        }
        assert!(
            classify(
                &r,
                &allowed,
                r.before_lock_digest.as_deref(),
                &[Observation {
                    live: Some(format!("sha256:{}", "c".repeat(64))),
                    backup: b
                }]
            )
            .is_err()
        );
    }
    #[test]
    fn changed_and_unchanged_commit_points() {
        let (mut r, allowed) = fixture();
        let o = [Observation {
            live: r.targets[0].after_digest.clone(),
            backup: r.targets[0].before_digest.clone(),
        }];
        r.phase = Phase::CommittingLock;
        assert_eq!(
            classify(&r, &allowed, Some(r.after_lock_digest.as_str()), &o).unwrap(),
            Recovery::RollForward
        );
        assert!(matches!(
            classify(&r, &allowed, r.before_lock_digest.as_deref(), &o).unwrap(),
            Recovery::RollBack(_)
        ));
        r.lock_changed = false;
        r.after_lock_digest = r.before_lock_digest.clone().unwrap();
        r.phase = Phase::ApplyingTrees;
        assert!(matches!(
            classify(&r, &allowed, r.before_lock_digest.as_deref(), &o).unwrap(),
            Recovery::RollBack(_)
        ));
        r.phase = Phase::Committed;
        assert_eq!(
            classify(&r, &allowed, r.before_lock_digest.as_deref(), &o).unwrap(),
            Recovery::RollForward
        );
    }
    #[test]
    fn syncing_db_requires_intent_and_matching_lock_for_both_lock_modes() {
        for changed in [false, true] {
            let (mut record, allowed) = fixture();
            record.lock_changed = changed;
            if !changed {
                record.after_lock_digest = record.before_lock_digest.clone().unwrap();
            }
            record.phase = Phase::SyncingDb;
            record.db_sync_intent = Some(crate::DbSyncIntent {
                sync_tx_id: "sync".into(),
                target_db_authority_id: "authority".into(),
                target_db_path: "/database".into(),
                intent_digest: "digest".into(),
                store_scope: "project".into(),
                canonical_store_root: "/scope".into(),
                after_lock_digest: record.after_lock_digest.clone(),
            });
            let observed = [Observation {
                live: record.targets[0].after_digest.clone(),
                backup: record.targets[0].before_digest.clone(),
            }];
            assert_eq!(
                classify(
                    &record,
                    &allowed,
                    Some(&record.after_lock_digest),
                    &observed
                )
                .unwrap(),
                Recovery::RollForward
            );
            assert!(classify(&record, &allowed, Some("wrong"), &observed).is_err());
            record.db_sync_intent = None;
            assert!(
                classify(
                    &record,
                    &allowed,
                    Some(&record.after_lock_digest),
                    &observed
                )
                .is_err()
            );
        }
    }
    #[test]
    fn fresh_and_removal_rollback() {
        let (mut r, allowed) = fixture();
        let before = r.targets[0].before_digest.clone();
        let after = r.targets[0].after_digest.clone();
        r.targets[0].before_digest = None;
        for (live, expected) in [
            (None, RollbackAction::None),
            (after, RollbackAction::Vacate),
        ] {
            assert_eq!(
                classify(
                    &r,
                    &allowed,
                    r.before_lock_digest.as_deref(),
                    &[Observation { live, backup: None }]
                )
                .unwrap(),
                Recovery::RollBack(vec![expected])
            );
        }
        r.targets[0].before_digest = before.clone();
        r.targets[0].after_digest = None;
        assert_eq!(
            classify(
                &r,
                &allowed,
                r.before_lock_digest.as_deref(),
                &[Observation {
                    live: None,
                    backup: before.clone()
                }]
            )
            .unwrap(),
            Recovery::RollBack(vec![RollbackAction::Restore])
        );
        assert!(
            classify(
                &r,
                &allowed,
                r.before_lock_digest.as_deref(),
                &[Observation {
                    live: before.clone(),
                    backup: before
                }]
            )
            .is_err()
        );
    }
    #[test]
    fn first_lock_commit_distinguishes_absence_from_an_empty_file_hash() {
        const EMPTY_FILE_DIGEST: &str =
            "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
        let (mut record, allowed) = fixture();
        record.before_lock_digest = None;
        record.targets[0].before_digest = None;
        let absent = [Observation {
            live: None,
            backup: None,
        }];
        record.phase = Phase::Preparing;
        assert_eq!(
            classify(&record, &allowed, None, &absent).unwrap(),
            Recovery::RollBack(vec![RollbackAction::None])
        );
        let applied = [Observation {
            live: record.targets[0].after_digest.clone(),
            backup: None,
        }];
        for phase in [Phase::ApplyingTrees, Phase::CommittingLock] {
            record.phase = phase;
            assert_eq!(
                classify(&record, &allowed, None, &applied).unwrap(),
                Recovery::RollBack(vec![RollbackAction::Vacate])
            );
            assert!(classify(&record, &allowed, Some(EMPTY_FILE_DIGEST), &applied).is_err());
        }
        assert_eq!(
            classify(
                &record,
                &allowed,
                Some(record.after_lock_digest.as_str()),
                &applied
            )
            .unwrap(),
            Recovery::RollForward
        );
        record.phase = Phase::Committed;
        assert!(classify(&record, &allowed, None, &applied).is_err());
        assert_eq!(
            classify(
                &record,
                &allowed,
                Some(record.after_lock_digest.as_str()),
                &applied
            )
            .unwrap(),
            Recovery::RollForward
        );

        record.phase = Phase::CommittingLock;
        record.before_lock_digest = Some(EMPTY_FILE_DIGEST.to_owned());
        assert!(classify(&record, &allowed, None, &applied).is_err());
        assert_eq!(
            classify(&record, &allowed, Some(EMPTY_FILE_DIGEST), &applied).unwrap(),
            Recovery::RollBack(vec![RollbackAction::Vacate])
        );
    }

    #[test]
    fn all_targets_are_classified_before_actions_are_returned() {
        let (mut r, mut allowed) = fixture();
        let mut second = r.targets[0].clone();
        second.live_path = "packages/bar".into();
        second.backup_path = second.backup_path.replace("/foo", "/bar");
        allowed.insert(second.live_path.clone());
        r.targets.push(second);
        let observations = [
            Observation {
                live: r.targets[0].after_digest.clone(),
                backup: r.targets[0].before_digest.clone(),
            },
            Observation {
                live: None,
                backup: None,
            },
        ];
        assert!(classify(&r, &allowed, r.before_lock_digest.as_deref(), &observations).is_err());
    }
    #[test]
    fn committed_requires_after_lock_and_verified_tree_and_backup() {
        let (mut r, allowed) = fixture();
        r.phase = Phase::Committed;
        let good = Observation {
            live: r.targets[0].after_digest.clone(),
            backup: r.targets[0].before_digest.clone(),
        };
        assert!(classify(&r, &allowed, r.before_lock_digest.as_deref(), &[good]).is_err());
        let bad = Observation {
            live: r.targets[0].after_digest.clone(),
            backup: Some(format!("sha256:{}", "c".repeat(64))),
        };
        assert!(classify(&r, &allowed, Some(r.after_lock_digest.as_str()), &[bad]).is_err());
        let bad = Observation {
            live: r.targets[0].before_digest.clone(),
            backup: None,
        };
        assert!(classify(&r, &allowed, Some(r.after_lock_digest.as_str()), &[bad]).is_err());
    }
}
