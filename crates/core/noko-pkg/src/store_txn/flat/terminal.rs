//! Recovery after the last independent package authority has been retired.

use super::{
    BoundTarget, JOURNAL_NAME, Record, Recovery, RollbackAction, Root, StoreGuard, SyncMode,
    TargetKind, TransactionError, TransactionRoots, assembly, bind_targets, classify,
    finish_retirement, lock_artifact_names, missing, require_journal, txn_retirement,
};
use std::collections::HashSet;

/// Check the final state without using any claimed path to authorize a live mutation.
/// A recorded retirement checkpoint permits cleanup of its already sealed assembly.
pub(super) fn clear(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    claimed: &HashSet<String>,
    authorized: &HashSet<String>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), TransactionError> {
    let (targets, _, forward) = verify_settled(guard, roots, record, claimed, authorized)?;
    if let Some(intent) = &record.db_sync_intent {
        if (forward && record.phase != crate::pkgtxn::Phase::Committed)
            || (!forward && record.target_retirement.is_none() && !record.assembly_retiring())
        {
            return Err(TransactionError::Unsafe);
        }
        guard.require_current_lock()?;
        require_journal(guard, record, claimed)?;
        let hook = hook.ok_or(TransactionError::Unsafe)?;
        hook.verify_recovery_authority(intent)
            .map_err(TransactionError::DbSync)?;
    }
    for target in &targets {
        target.layout.require_current_parent()?;
        target.layout.parent.sync_dir(SyncMode::FullBarrier)?;
    }
    roots.lock.sync_dir(SyncMode::FullBarrier)?;
    let packages = guard.root();
    packages.sync_dir(SyncMode::FullBarrier)?;
    // Recheck the selected lock, target bindings and exact absence after barriers.
    let (_, unlisted_package, confirmed_forward) =
        verify_settled(guard, roots, record, claimed, authorized)?;
    if confirmed_forward != forward {
        return Err(TransactionError::Unsafe);
    }
    guard.require_current_lock()?;
    require_journal(guard, record, claimed)?;
    if let Some(intent) = &record.db_sync_intent {
        let hook = hook.ok_or(TransactionError::Unsafe)?;
        if forward {
            hook.on_roll_forward(intent)
        } else {
            hook.on_roll_back(intent)
        }
        .map_err(TransactionError::DbSync)?;
    }

    if record.assembly_retiring() && !unlisted_package {
        return finish_retirement(guard, roots, record, claimed);
    }
    packages.unlink_at(JOURNAL_NAME)?;
    packages.sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}

fn verify_settled(
    guard: &StoreGuard,
    roots: &TransactionRoots<'_>,
    record: &Record,
    claimed: &HashSet<String>,
    authorized: &HashSet<String>,
) -> Result<(Vec<BoundTarget>, bool, bool), TransactionError> {
    let targets = bind_targets(guard, roots, record, claimed)?;
    let forward = match classify(guard, roots, record, claimed, &targets)? {
        Recovery::RollForward => true,
        Recovery::RollBack(actions)
            if actions.iter().all(|action| *action == RollbackAction::None) =>
        {
            false
        }
        _ => return Err(TransactionError::Unsafe),
    };
    let bucket = txn_retirement::bucket_name(&record.transaction_id);
    require_absent(roots.lock, &bucket)?;
    if !record.assembly_retiring() {
        let (lock_stage, lock_backup) = lock_artifact_names(record);
        require_absent(roots.lock, &lock_stage)?;
        require_absent(roots.lock, &lock_backup)?;
        assembly::require_absent(guard, record)?;
    }
    let mut unlisted_package = false;
    for target in &targets {
        let layout = &target.layout;
        layout.require_current_parent()?;
        if !authorized.contains(&target.record.live_path) {
            let expected = if forward {
                &target.record.after_digest
            } else {
                &target.record.before_digest
            };
            if expected.is_none() {
                require_absent(&layout.parent, &layout.live)?;
            } else {
                if !record.assembly_retiring() || forward {
                    return Err(TransactionError::Unsafe);
                }
                match target.record.kind {
                    // A standalone skill may predate the first lock.
                    TargetKind::Skill => {}
                    TargetKind::Package
                        if record.target_retirement.is_some()
                            && target.record.after_digest.is_some() =>
                    {
                        unlisted_package = true;
                    }
                    TargetKind::Receipt
                        if record.target_retirement.is_some()
                            && target.record.after_digest.is_some()
                            && receipt_matches_unlisted_package(
                                &target.record,
                                &targets,
                                authorized,
                            ) =>
                    {
                        unlisted_package = true;
                    }
                    _ => return Err(TransactionError::Unsafe),
                }
            }
        }
        for leaf in [&layout.stage, &layout.backup, &layout.discard, &bucket] {
            require_absent(&layout.parent, leaf)?;
        }
    }
    if unlisted_package {
        // An explicit overwrite may have restored an unlisted package and
        // its corresponding private receipt. Classification already matched
        // their raw preimages. Proceed only once all source evidence is gone.
        let (lock_stage, lock_backup) = lock_artifact_names(record);
        require_absent(roots.lock, &lock_stage)?;
        require_absent(roots.lock, &lock_backup)?;
        assembly::require_absent(guard, record)?;
    }
    if (!record.assembly_retiring() || unlisted_package)
        && guard.root().names_at("")?.iter().any(|name| {
            [
                ".pkg-txn-stage-",
                ".pkg-txn-prepared-",
                ".pkg-txn.json.tmp-",
            ]
            .iter()
            .any(|prefix| name.to_ascii_lowercase().starts_with(prefix))
        })
    {
        return Err(TransactionError::Unsafe);
    }
    Ok((targets, unlisted_package, forward))
}

fn receipt_matches_unlisted_package(
    receipt: &crate::pkgtxn::Target,
    targets: &[BoundTarget],
    authorized: &HashSet<String>,
) -> bool {
    let Some(key) = receipt
        .live_path
        .strip_prefix("packages/.pkg-admissions/")
        .and_then(|leaf| leaf.strip_suffix(".json"))
    else {
        return false;
    };
    targets.iter().any(|candidate| {
        let package = &candidate.record;
        package.kind == TargetKind::Package
            && !authorized.contains(&package.live_path)
            && package.before_digest.is_some()
            && package.after_digest.is_some()
            && package.live_path.strip_prefix("packages/") == Some(key)
    })
}

fn require_absent(parent: &Root, leaf: &str) -> Result<(), TransactionError> {
    if parent
        .names_at("")?
        .iter()
        .any(|entry| entry.eq_ignore_ascii_case(leaf))
    {
        return Err(TransactionError::Unsafe);
    }
    match parent.stat_at(leaf) {
        Err(error) if missing(&error) => Ok(()),
        Err(error) => Err(error.into()),
        Ok(_) => Err(TransactionError::Unsafe),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        package_store::{PackageStore, StoreConfig, StoreError},
        pkgtxn::{AssemblyAuthority, AssemblyInput, LockSelector, Phase, Target, digest},
        skills::SkillScope,
        store_txn::persist_journal,
        txn_target_digest::observe_target,
    };
    use std::{cell::Cell, fs, os::unix::fs::MetadataExt};

    struct RecoveryHook {
        deny: Cell<bool>,
        fail: Cell<bool>,
        rollbacks: Cell<usize>,
        forwards: Cell<usize>,
    }

    impl crate::PackageDbSyncHook for RecoveryHook {
        fn prepare_intent(
            &self,
            _: &StoreGuard,
            _: &crate::DbSyncPrepareContext,
        ) -> Result<Option<crate::DbSyncIntent>, String> {
            unreachable!()
        }
        fn verify_recovery_authority(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            if self.deny.get() {
                Err("denied".into())
            } else {
                Ok(())
            }
        }
        fn on_roll_forward(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            self.forwards.set(self.forwards.get() + 1);
            if self.fail.get() {
                Err("failed".into())
            } else {
                Ok(())
            }
        }
        fn on_roll_back(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
            self.rollbacks.set(self.rollbacks.get() + 1);
            if self.fail.get() {
                Err("failed".into())
            } else {
                Ok(())
            }
        }
        fn on_clean_store_startup(&self, _: &std::path::Path) -> Result<(), String> {
            Ok(())
        }
    }

    #[test]
    fn committed_removal_replays_hook_but_syncing_db_is_not_terminal() {
        let temporary = tempfile::tempdir().unwrap();
        let project = temporary.path().canonicalize().unwrap();
        let scope_path = project.join("scope");
        let lock_path = project.join("lock");
        fs::create_dir_all(scope_path.join("packages")).unwrap();
        fs::create_dir(&lock_path).unwrap();
        let scope = Root::open(&scope_path, true, None).unwrap();
        let lock = Root::open(&lock_path, true, None).unwrap();
        let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
        let roots = TransactionRoots::new(&scope, &lock, LockSelector::Canonical).with_skill_scope(
            SkillScope::Project {
                working_directory: &project,
            },
        );
        let lock_bytes = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
        lock.write_atomic("noko-lock.json", lock_bytes, 0o600)
            .unwrap();
        let id = uuid::Uuid::new_v4().to_string();
        let mut record = Record {
            transaction_id: id.clone(),
            phase: Phase::Preparing,
            db_sync_intent: Some(crate::DbSyncIntent {
                sync_tx_id: "sync".into(),
                target_db_authority_id: "authority".into(),
                target_db_path: "/database".into(),
                intent_digest: "digest".into(),
                store_scope: "project".into(),
                canonical_store_root: "/scope".into(),
                after_lock_digest: digest(lock_bytes),
            }),
            lock_changed: true,
            before_lock_digest: None,
            after_lock_digest: digest(lock_bytes),
            lock_authority: Some(roots.authority().unwrap()),
            flat_authority: None,
            assembly: None,
            target_retirement: None,
            targets: vec![Target {
                kind: TargetKind::Package,
                live_path: "packages/fixture".into(),
                backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
                before_digest: Some(digest(b"old")),
                after_digest: None,
            }],
        };
        let claimed = HashSet::from(["packages/fixture".to_owned()]);
        roots
            .bind_flat_authority(&guard, &mut record, &claimed)
            .unwrap();
        record.target_retirement = Some(Default::default());
        record.phase = Phase::SyncingDb;
        persist_journal(&guard, &record, &claimed).unwrap();
        let hook = RecoveryHook {
            deny: Cell::new(false),
            fail: Cell::new(false),
            rollbacks: Cell::new(0),
            forwards: Cell::new(0),
        };
        let empty = HashSet::new();
        let pending = fs::read(scope_path.join("packages").join(JOURNAL_NAME)).unwrap();
        assert!(matches!(
            clear(&guard, &roots, &record, &claimed, &empty, Some(&hook)),
            Err(TransactionError::Unsafe)
        ));
        assert_eq!(
            fs::read(scope_path.join("packages").join(JOURNAL_NAME)).unwrap(),
            pending
        );
        assert_eq!(hook.forwards.get(), 0);
        record.phase = Phase::Committed;
        persist_journal(&guard, &record, &claimed).unwrap();
        let pending = fs::read(scope_path.join("packages").join(JOURNAL_NAME)).unwrap();
        hook.fail.set(true);
        assert!(clear(&guard, &roots, &record, &claimed, &empty, Some(&hook)).is_err());
        assert_eq!(
            fs::read(scope_path.join("packages").join(JOURNAL_NAME)).unwrap(),
            pending
        );
        hook.fail.set(false);
        clear(&guard, &roots, &record, &claimed, &empty, Some(&hook)).unwrap();
        assert_eq!(hook.forwards.get(), 2);
        assert_eq!(hook.rollbacks.get(), 0);
        assert!(!scope_path.join("packages").join(JOURNAL_NAME).exists());
    }

    #[test]
    fn public_mixed_rollback_can_retire_its_journal_after_restoring_a_standalone_skill() {
        let temporary = tempfile::tempdir().unwrap();
        let project = temporary.path().canonicalize().unwrap();
        let scope_path = project.join(".noko");
        let lock_path = project.join("lock-root");
        let packages = scope_path.join("packages");
        fs::create_dir_all(&packages).unwrap();
        fs::create_dir(&lock_path).unwrap();
        let scope = Root::open(&scope_path, true, None).unwrap();
        let lock = Root::open(&lock_path, true, None).unwrap();
        let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
        let skill_scope = SkillScope::Project {
            working_directory: &project,
        };
        let roots = TransactionRoots::new(&scope, &lock, LockSelector::Canonical)
            .with_skill_scope(skill_scope);
        fs::create_dir_all(project.join(".agents/skills/rules")).unwrap();
        let skill = project.join(".agents/skills/rules/AGENTS.md");
        let old = b"standalone authored skill";
        fs::write(&skill, old).unwrap();
        let inode = fs::metadata(&skill).unwrap().ino();
        let id = uuid::Uuid::new_v4().to_string();
        let package_stage = format!(".noko-pkg-stage-{id}");
        let skill_stage = format!(".noko-skill-stage-{id}");
        let capture_input = |input: &str| {
            guard.root().mkdir_at(input, 0o700).unwrap();
            let identity = guard.root().open_dir(input).unwrap().identity();
            let digest = observe_target(guard.root(), input).unwrap().unwrap();
            AssemblyInput {
                device: identity.dev,
                inode: identity.ino,
                digest,
            }
        };
        let assembly = AssemblyAuthority {
            package: capture_input(&package_stage),
            skills: Some(capture_input(&skill_stage)),
            retiring: false,
        };
        let mut record = Record {
            transaction_id: id.clone(),
            phase: Phase::Preparing,
            db_sync_intent: None,
            lock_changed: true,
            before_lock_digest: None,
            after_lock_digest: digest(b"retired staged lock bytes"),
            lock_authority: Some(roots.authority().unwrap()),
            flat_authority: None,
            assembly: None,
            target_retirement: None,
            targets: vec![
                Target {
                    kind: TargetKind::Package,
                    live_path: "packages/fixture".into(),
                    backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
                    before_digest: None,
                    after_digest: Some(digest(b"retired package stage")),
                },
                Target {
                    kind: TargetKind::Skill,
                    live_path: ".txn-skill/agents/rules".into(),
                    backup_path: format!(".txn-skill/agents/.noko-skill-backup-{id}/rules"),
                    before_digest: Some(digest(old)),
                    after_digest: Some(digest(b"retired skill stage")),
                },
            ],
        };
        let allowed = record
            .targets
            .iter()
            .map(|target| target.live_path.clone())
            .collect();
        roots
            .bind_flat_authority(&guard, &mut record, &allowed)
            .unwrap();
        for stage in [&package_stage, &skill_stage] {
            guard.root().remove_sealed_tree(stage).unwrap();
        }
        record.phase = Phase::ApplyingTrees;
        record.assembly = Some(AssemblyAuthority {
            retiring: true,
            ..assembly
        });
        let mut hooked = record.clone();
        hooked.target_retirement = Some(Default::default());
        hooked.db_sync_intent = Some(crate::DbSyncIntent {
            sync_tx_id: "sync".into(),
            target_db_authority_id: "authority".into(),
            target_db_path: "/database".into(),
            intent_digest: "digest".into(),
            store_scope: "project".into(),
            canonical_store_root: "/scope".into(),
            after_lock_digest: hooked.after_lock_digest.clone(),
        });
        persist_journal(&guard, &hooked, &allowed).unwrap();
        let pending = fs::read(packages.join(JOURNAL_NAME)).unwrap();
        let empty = HashSet::new();
        let hook = RecoveryHook {
            deny: Cell::new(true),
            fail: Cell::new(false),
            rollbacks: Cell::new(0),
            forwards: Cell::new(0),
        };
        assert!(matches!(
            clear(&guard, &roots, &hooked, &allowed, &empty, None),
            Err(TransactionError::Unsafe)
        ));
        assert!(clear(&guard, &roots, &hooked, &allowed, &empty, Some(&hook)).is_err());
        assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), pending);
        assert_eq!(hook.rollbacks.get(), 0);
        hook.deny.set(false);
        hook.fail.set(true);
        assert!(clear(&guard, &roots, &hooked, &allowed, &empty, Some(&hook)).is_err());
        assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), pending);
        assert_eq!(hook.rollbacks.get(), 1);
        hook.fail.set(false);
        clear(&guard, &roots, &hooked, &allowed, &empty, Some(&hook)).unwrap();
        assert_eq!(hook.rollbacks.get(), 2);
        assert_eq!(hook.forwards.get(), 0);
        assert!(!packages.join(JOURNAL_NAME).exists());
        persist_journal(&guard, &record, &allowed).unwrap();
        drop(guard);
        let store = PackageStore::new(
            StoreConfig::with_lockfile_root(scope_path, lock_path),
            skill_scope,
        );

        fs::write(&skill, b"unexpected change after rollback").unwrap();
        assert!(matches!(
            store.read::<()>(true, |_, _, _, _| panic!("mismatched skill reached reader")),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        assert!(packages.join(JOURNAL_NAME).is_file());
        assert_eq!(
            fs::read(&skill).unwrap(),
            b"unexpected change after rollback"
        );
        fs::write(&skill, old).unwrap();
        store
            .read(true, |_, _, _, current| {
                assert!(current.selected_name.is_none());
                Ok(())
            })
            .unwrap();
        assert_eq!(fs::metadata(&skill).unwrap().ino(), inode);
        assert_eq!(fs::read(&skill).unwrap(), old);
        assert!(!packages.join(JOURNAL_NAME).exists());
    }

    #[test]
    fn public_reopen_retires_settled_unlisted_package_overwrite() {
        use crate::{
            install_plan::Candidate,
            materialize::source,
            package_store::{
                InstallSource, OperationOptions, StageInput, StageMode, StageOptions,
                prepare_exclusive_pinned, stage_upserts_with_lock_root,
            },
            scanner::{ContainerRequest, Mode},
        };
        use noko_fsafe::{FaultHooks, FaultPoint, FsafeError};
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };

        struct StopBeforeLockCommit(AtomicUsize);
        impl FaultHooks for StopBeforeLockCommit {
            fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
                if point == FaultPoint::AfterRename
                    && path == JOURNAL_NAME
                    && self.0.fetch_add(1, Ordering::Relaxed) == 2
                {
                    return Err(FsafeError::FaultInjected(point, path.into()));
                }
                Ok(())
            }
        }

        struct StopBeforeJournalUnlink;
        impl FaultHooks for StopBeforeJournalUnlink {
            fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
                if point == FaultPoint::BeforeLeafOpen && path == JOURNAL_NAME {
                    return Err(FsafeError::FaultInjected(point, path.into()));
                }
                Ok(())
            }
        }

        let temporary = tempfile::tempdir().unwrap();
        let project = temporary.path().canonicalize().unwrap();
        let scope_path = project.join(".noko");
        let lock_path = project.join("lock-root");
        let packages = scope_path.join("packages");
        let original = packages.join("fixture");
        let prior_source = project.join("prior-source");
        let working_source = project.join("source");
        fs::create_dir_all(&packages).unwrap();
        fs::create_dir(&lock_path).unwrap();
        fs::create_dir(&prior_source).unwrap();
        fs::create_dir(&working_source).unwrap();
        let prior_bytes = b"original unlisted payload";
        let next_bytes = b"new trusted payload";
        for (path, version, bytes) in [
            (&prior_source, "1.0.0", prior_bytes.as_slice()),
            (&working_source, "2.0.0", next_bytes.as_slice()),
        ] {
            fs::write(
                path.join("noko-plugin.toml"),
                format!("id='fixture'\nname='Fixture'\nversion='{version}'\n"),
            )
            .unwrap();
            fs::write(path.join("payload"), bytes).unwrap();
        }
        let config = StoreConfig::with_lockfile_root(scope_path.clone(), lock_path.clone());
        let skill_scope = SkillScope::Project {
            working_directory: &project,
        };
        let old_source = source(&prior_source, &project, None).unwrap();
        let initial = [InstallSource {
            materialized: &old_source,
            expected_digest: old_source.inspection().digest(),
            branch: None,
        }];
        let store = PackageStore::new(config.clone(), skill_scope);
        store
            .install(&initial, OperationOptions::default(), |_| false)
            .unwrap();
        let prior_receipt = packages.join(".pkg-admissions/fixture.json");
        let receipt_bytes = fs::read(&prior_receipt).unwrap();
        let receipt_stat = fs::metadata(&prior_receipt).unwrap();
        assert_eq!(receipt_stat.mode() & 0o7777, 0o600);
        let original_inode = fs::metadata(&original).unwrap().ino();
        let package_root = Root::open(&packages, true, None).unwrap();
        let original_raw = observe_target(&package_root, "fixture").unwrap();

        let neighbor = packages.join("unrelated");
        fs::write(&neighbor, b"untouched").unwrap();
        let neighbor_inode = fs::metadata(&neighbor).unwrap().ino();
        let raw_lock = b" \n{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
        let selected = lock_path.join("noko-lock.json");
        fs::write(&selected, raw_lock).unwrap();
        let selected_inode = fs::metadata(&selected).unwrap().ino();
        let materialized = source(&working_source, &project, None).unwrap();
        let candidates = [Candidate {
            registry: None,
            inspection: materialized.inspection(),
            source: materialized.source().clone(),
            branch: None,
            expected_digest: materialized.inspection().digest(),
        }];
        let unforced = [InstallSource {
            materialized: &materialized,
            expected_digest: materialized.inspection().digest(),
            branch: None,
        }];
        assert!(matches!(
            store.install(&unforced, OperationOptions::default(), |_| false),
            Err(StoreError::AlreadyInstalled(name)) if name == "fixture"
        ));
        let (batch, lock_bytes) = prepare_exclusive_pinned(
            &config,
            |_, _, _| unreachable!(),
            |scope, lock, guard, selected| {
                assert!(selected.decoded_or_default()?.packages.is_empty());
                let plan = selected.plan_upsert(&candidates)?;
                let batch = stage_upserts_with_lock_root(
                    scope,
                    lock,
                    guard,
                    &StageInput {
                        snapshot: selected,
                        plan: &plan,
                        candidates: &candidates,
                        sources: &[&materialized],
                        mode: StageMode::Upsert,
                    },
                    StageOptions {
                        skill_scope,
                        overwrite: true,
                        scan_mode: Mode::Off,
                        container: ContainerRequest::Off,
                    },
                    |_| false,
                )?;
                Ok((batch, plan.lock_bytes))
            },
        )
        .unwrap();
        drop(materialized);
        fs::remove_dir_all(working_source).unwrap();

        let scope = Root::open(&scope_path, true, None).unwrap();
        let lock = Root::open(&lock_path, true, None).unwrap();
        let roots = TransactionRoots::new(&scope, &lock, LockSelector::Canonical)
            .with_skill_scope(skill_scope);
        let guard = StoreGuard::exclusive_existing(
            Root::open(
                &packages,
                true,
                Some(Arc::new(StopBeforeLockCommit(AtomicUsize::new(0)))),
            )
            .unwrap(),
        )
        .unwrap();
        let expected_paths = HashSet::from([
            "packages/fixture".to_owned(),
            "packages/.pkg-admissions/fixture.json".to_owned(),
        ]);
        assert!(
            crate::store_txn::execute_batch_with_roots(
                &guard,
                &roots,
                &batch,
                &HashSet::new(),
                &lock_bytes,
            )
            .is_err()
        );
        let journal_path = packages.join(JOURNAL_NAME);
        let pending =
            crate::pkgtxn::decode(&fs::read(&journal_path).unwrap(), &expected_paths).unwrap();
        assert_eq!(pending.phase, Phase::CommittingLock);
        assert_eq!(fs::read(original.join("payload")).unwrap(), next_bytes);
        assert_ne!(fs::metadata(&original).unwrap().ino(), original_inode);
        assert_eq!(fs::read(&selected).unwrap(), raw_lock);
        assert_ne!(fs::read(&prior_receipt).unwrap(), receipt_bytes);
        drop(guard);

        let guard = StoreGuard::exclusive_existing(
            Root::open(&packages, true, Some(Arc::new(StopBeforeJournalUnlink))).unwrap(),
        )
        .unwrap();
        assert!(matches!(
            crate::store_txn::recover_with_roots(&guard, &roots, &expected_paths),
            Err(TransactionError::Filesystem(FsafeError::FaultInjected(
                FaultPoint::BeforeLeafOpen,
                _
            )))
        ));
        let journal = fs::read(&journal_path).unwrap();
        let settled = crate::pkgtxn::decode(&journal, &expected_paths).unwrap();
        assert!(settled.assembly_retiring());
        assert!(settled.target_retirement.is_some());
        let (lock_stage, lock_backup) = lock_artifact_names(&settled);
        assert!(!lock_path.join(lock_stage).exists());
        assert!(!lock_path.join(lock_backup).exists());
        assert_eq!(fs::metadata(&original).unwrap().ino(), original_inode);
        assert_eq!(fs::read(original.join("payload")).unwrap(), prior_bytes);
        drop(guard);

        assert_eq!(fs::read(&prior_receipt).unwrap(), receipt_bytes);
        assert_eq!(
            fs::metadata(&prior_receipt).unwrap().ino(),
            receipt_stat.ino()
        );
        let first = PackageStore::new(config.clone(), skill_scope);
        fs::write(
            original.join("payload"),
            b"unadmitted replacement after rollback",
        )
        .unwrap();
        assert!(matches!(
            first.read::<()>(true, |_, _, _, _| unreachable!()),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        assert_eq!(fs::read(&journal_path).unwrap(), journal);
        assert_eq!(fs::metadata(&original).unwrap().ino(), original_inode);
        assert_eq!(
            fs::read(original.join("payload")).unwrap(),
            b"unadmitted replacement after rollback"
        );
        assert_eq!(fs::read(&selected).unwrap(), raw_lock);
        fs::write(original.join("payload"), prior_bytes).unwrap();

        fs::write(&prior_receipt, b"unexpected private receipt bytes").unwrap();
        assert!(matches!(
            first.read::<()>(true, |_, _, _, _| unreachable!()),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        assert_eq!(fs::read(&journal_path).unwrap(), journal);
        assert_eq!(
            fs::metadata(&prior_receipt).unwrap().ino(),
            receipt_stat.ino()
        );
        assert_eq!(
            fs::read(&prior_receipt).unwrap(),
            b"unexpected private receipt bytes"
        );
        fs::write(&prior_receipt, &receipt_bytes).unwrap();

        let foreign_stage = format!(".pkg-txn-prepared-{}", uuid::Uuid::new_v4());
        package_root
            .write_atomic(&foreign_stage, &journal, 0o600)
            .unwrap();
        let foreign_stage_inode = fs::metadata(packages.join(&foreign_stage)).unwrap().ino();
        assert!(matches!(
            first.read::<()>(true, |_, _, _, _| unreachable!()),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        assert_eq!(
            fs::metadata(packages.join(&foreign_stage)).unwrap().ino(),
            foreign_stage_inode
        );
        assert_eq!(fs::read(packages.join(&foreign_stage)).unwrap(), journal);
        assert_eq!(fs::read(&journal_path).unwrap(), journal);
        package_root.unlink_at(&foreign_stage).unwrap();

        for _ in 0..2 {
            let reopened = PackageStore::new(config.clone(), skill_scope);
            reopened
                .read(true, |_, _, _, current| {
                    assert_eq!(current.selected_bytes.as_deref(), Some(raw_lock.as_slice()));
                    assert!(
                        !current
                            .decoded_or_default()?
                            .packages
                            .contains_key("fixture")
                    );
                    Ok(())
                })
                .unwrap();
            assert!(!journal_path.exists());
            assert_eq!(fs::metadata(&original).unwrap().ino(), original_inode);
            assert_eq!(fs::read(original.join("payload")).unwrap(), prior_bytes);
            assert_eq!(
                observe_target(&package_root, "fixture").unwrap(),
                original_raw
            );
            assert_eq!(
                fs::metadata(&prior_receipt).unwrap().ino(),
                receipt_stat.ino()
            );
            assert_eq!(fs::read(&prior_receipt).unwrap(), receipt_bytes);
            assert_eq!(fs::metadata(&selected).unwrap().ino(), selected_inode);
            assert_eq!(fs::read(&selected).unwrap(), raw_lock);
            assert_eq!(fs::metadata(&neighbor).unwrap().ino(), neighbor_inode);
            assert_eq!(fs::read(&neighbor).unwrap(), b"untouched");
        }
    }
}
