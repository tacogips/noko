use super::*;
use std::cell::Cell;

struct Hook {
    deny: Cell<bool>,
    fail_callback: Cell<bool>,
    forwards: Cell<usize>,
    rollbacks: Cell<usize>,
    packages: PathBuf,
}

impl crate::PackageDbSyncHook for Hook {
    fn prepare_intent(
        &self,
        _: &StoreGuard,
        context: &crate::DbSyncPrepareContext,
    ) -> Result<Option<crate::DbSyncIntent>, String> {
        Ok(Some(crate::DbSyncIntent {
            sync_tx_id: "sync".into(),
            target_db_authority_id: "authority".into(),
            target_db_path: "/database".into(),
            intent_digest: "digest".into(),
            store_scope: "project".into(),
            canonical_store_root: "/scope".into(),
            after_lock_digest: context.after_lock_digest.clone(),
        }))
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
        if self.fail_callback.get() {
            Err("failed".into())
        } else {
            Ok(())
        }
    }
    fn on_roll_back(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
        assert_eq!(
            fs::read(self.packages.join("fixture/data")).unwrap(),
            b"before"
        );
        assert!(self.packages.join(JOURNAL_NAME).exists());
        self.rollbacks.set(self.rollbacks.get() + 1);
        if self.fail_callback.get() {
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
fn recovery_preflight_and_callback_preserve_journal_on_failure() {
    let lock = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
    for (forward, changed) in [(false, false), (true, false), (false, true), (true, true)] {
        let f = Fixture::new();
        let scope = Root::open(&f.scope, true, None).unwrap();
        let admin = Root::open(&f.admin, true, None).unwrap();
        let roots = f.roots(&scope, &admin);
        let new_lock = if changed {
            [b" \n".as_slice(), lock].concat()
        } else {
            lock.to_vec()
        };
        let (mut record, allowed) = prepare(&roots, lock, &new_lock);
        let lock_path = f.admin.join("noko-lock.json");
        let original_inode = fs::metadata(&lock_path).unwrap().ino();
        let packages = f.scope.join("packages");
        let hook = Hook {
            deny: Cell::new(false),
            fail_callback: Cell::new(forward),
            forwards: Cell::new(0),
            rollbacks: Cell::new(0),
            packages: packages.clone(),
        };
        let root = if forward {
            Root::open(&packages, true, None).unwrap()
        } else {
            Root::open(
                &packages,
                true,
                Some(Arc::new(FailAtCommit {
                    point: FaultPoint::BeforeRename,
                    writes: AtomicUsize::new(0),
                    journal: true,
                })),
            )
            .unwrap()
        };
        let guard = StoreGuard::exclusive(root).unwrap();
        assert!(
            execute_with_hook(
                &guard,
                &roots,
                &mut record,
                &allowed,
                &new_lock,
                None,
                Some(&hook)
            )
            .is_err()
        );
        drop(guard);
        if forward {
            let reader = crate::installed::InstalledReader::new(packages.clone(), f.admin.clone());
            assert!(matches!(
                reader.with_shared_guard_and_lock_digest(|_, _| Ok(())),
                Err(crate::installed::InstalledError::PendingPackageTransaction)
            ));
        }
        let guard = StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
        let journal = fs::read(packages.join(JOURNAL_NAME)).unwrap();
        let pending = pkgtxn::decode(&journal, &allowed).unwrap();
        assert_eq!(
            pending.phase,
            if forward {
                Phase::SyncingDb
            } else {
                Phase::ApplyingTrees
            }
        );
        assert!(pending.db_sync_intent.is_some());
        let before = fs::read(packages.join("fixture/data")).unwrap();
        assert!(matches!(
            recover_with_hook(&guard, &roots, &allowed, None),
            Err(TransactionError::Unsafe)
        ));
        assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
        assert_eq!(fs::read(packages.join("fixture/data")).unwrap(), before);
        assert_eq!(hook.forwards.get(), usize::from(forward));
        assert_eq!(hook.rollbacks.get(), 0);
        hook.deny.set(true);
        assert!(recover_with_hook(&guard, &roots, &allowed, Some(&hook)).is_err());
        assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
        assert_eq!(fs::read(packages.join("fixture/data")).unwrap(), before);
        assert_eq!(hook.forwards.get(), usize::from(forward));
        assert_eq!(hook.rollbacks.get(), 0);
        hook.deny.set(false);
        hook.fail_callback.set(true);
        assert!(recover_with_hook(&guard, &roots, &allowed, Some(&hook)).is_err());
        assert!(packages.join(JOURNAL_NAME).exists());
        assert_eq!(hook.forwards.get(), if forward { 2 } else { 0 });
        assert_eq!(hook.rollbacks.get(), usize::from(!forward));
        if !forward {
            assert_eq!(fs::read(packages.join("fixture/data")).unwrap(), b"before");
        }
        hook.fail_callback.set(false);
        recover_with_hook(&guard, &roots, &allowed, Some(&hook)).unwrap();
        assert_eq!(hook.forwards.get(), if forward { 3 } else { 0 });
        assert_eq!(hook.rollbacks.get(), if forward { 0 } else { 2 });
        if !changed {
            assert_eq!(fs::metadata(&lock_path).unwrap().ino(), original_inode);
        }
        f.assert_result(
            if forward { b"after" } else { b"before" },
            if forward { &new_lock } else { lock },
        );
    }
}

struct LifecycleHook {
    roll_forward: Cell<usize>,
    roll_back: Cell<usize>,
    verified: Cell<usize>,
}

impl crate::PackageDbSyncHook for LifecycleHook {
    fn prepare_intent(
        &self,
        _: &StoreGuard,
        context: &crate::DbSyncPrepareContext,
    ) -> Result<Option<crate::DbSyncIntent>, String> {
        Ok(Some(crate::DbSyncIntent {
            sync_tx_id: "sync".into(),
            target_db_authority_id: "authority".into(),
            target_db_path: "/database".into(),
            intent_digest: "digest".into(),
            store_scope: "project".into(),
            canonical_store_root: "/scope".into(),
            after_lock_digest: context.after_lock_digest.clone(),
        }))
    }
    fn verify_recovery_authority(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
        self.verified.set(self.verified.get() + 1);
        Ok(())
    }
    fn on_roll_forward(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
        self.roll_forward.set(self.roll_forward.get() + 1);
        Ok(())
    }
    fn on_roll_back(&self, _: &crate::DbSyncIntent) -> Result<(), String> {
        assert!(self.verified.get() > 0);
        self.roll_back.set(self.roll_back.get() + 1);
        Ok(())
    }
    fn on_clean_store_startup(&self, _: &std::path::Path) -> Result<(), String> {
        Ok(())
    }
}

struct FailAfterJournal;
impl FaultHooks for FailAfterJournal {
    fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
        if point == FaultPoint::AfterRename && path == JOURNAL_NAME {
            return Err(FsafeError::FaultInjected(point, path.into()));
        }
        Ok(())
    }
}

#[test]
fn staged_hook_lifecycle_and_preparing_handoff_recovery() {
    for crash in [false, true] {
        let f = Fixture::new();
        let (batch, lock) = build_mixed_batch(&f);
        let scope = Root::open(&f.scope, true, None).unwrap();
        let admin = Root::open(&f.admin, true, None).unwrap();
        let roots = f.roots(&scope, &admin);
        let hook = LifecycleHook {
            roll_forward: Cell::new(0),
            roll_back: Cell::new(0),
            verified: Cell::new(0),
        };
        let has_checkpoint = || {
            fs::read_dir(f.scope.join("packages"))
                .unwrap()
                .any(|entry| {
                    entry
                        .unwrap()
                        .file_name()
                        .to_string_lossy()
                        .starts_with(".noko-flat-checkpoint-")
                })
        };
        let fault = if crash {
            Some(Arc::new(FailAfterJournal) as Arc<dyn FaultHooks>)
        } else {
            None
        };
        let guard = StoreGuard::exclusive_existing(
            Root::open(&f.scope.join("packages"), true, fault).unwrap(),
        )
        .unwrap();
        let result = publish_batch_with_hook(
            &guard,
            &roots,
            &batch,
            &HashSet::new(),
            &lock,
            crate::DbSyncOperation::Install { overwrite: false },
            Some(&hook),
        );
        if !crash {
            result.unwrap();
            assert_eq!(hook.roll_forward.get(), 1);
            assert_eq!(hook.roll_back.get(), 0);
            assert!(!f.scope.join("packages").join(JOURNAL_NAME).exists());
        } else {
            assert!(result.is_err());
            assert!(has_checkpoint());
            let bytes = journal_bytes(&guard).unwrap().unwrap();
            let (record, allowed) = pkgtxn::inspect(&bytes).unwrap();
            assert_eq!(record.phase, Phase::Preparing);
            assert!(record.db_sync_intent.is_some());
            drop(guard);
            let guard =
                StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
            recover_with_hook(&guard, &roots, &allowed, Some(&hook)).unwrap();
            assert_eq!(hook.roll_back.get(), 1);
            assert_eq!(hook.roll_forward.get(), 0);
            assert!(!f.scope.join("packages").join(JOURNAL_NAME).exists());
        }
        assert!(!has_checkpoint());
    }
}
