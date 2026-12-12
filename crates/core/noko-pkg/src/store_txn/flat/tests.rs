use super::*;

#[path = "db_sync_tests.rs"]
mod db_sync_tests;
#[path = "preparation_tests.rs"]
mod preparation_tests;
use crate::{pkgtxn::LockSelector, skills::SkillScope};
use noko_fsafe::{FaultHooks, FaultPoint};
use std::{
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

/// Namespaced parent of the fixture's projected agents skill.
const SKILL_DIRECTORY: &str = ".agents/skills/rules";

struct Fixture {
    _temporary: Option<tempfile::TempDir>,
    scope: PathBuf,
    admin: PathBuf,
    project: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temporary = tempfile::tempdir().unwrap();
        let base = temporary.path().canonicalize().unwrap();
        let scope = base.join("scope");
        let admin = base.join("admin");
        let project = base.join("project");
        fs::create_dir_all(scope.join("packages")).unwrap();
        let root = Root::open(&scope, true, None).unwrap();
        root.mkdir_at("packages/.pkg-admissions", 0o700).unwrap();
        fs::create_dir(&admin).unwrap();
        fs::create_dir(&project).unwrap();
        fs::create_dir_all(project.join(SKILL_DIRECTORY)).unwrap();
        Self {
            _temporary: Some(temporary),
            scope,
            admin,
            project,
        }
    }

    fn roots<'a>(&'a self, scope: &'a Root, admin: &'a Root) -> TransactionRoots<'a> {
        TransactionRoots::new(scope, admin, LockSelector::Canonical).with_skill_scope(
            SkillScope::Project {
                working_directory: &self.project,
            },
        )
    }

    fn skill_dir(&self) -> PathBuf {
        self.project.join(SKILL_DIRECTORY)
    }

    fn live_skill(&self) -> PathBuf {
        self.skill_dir().join("AGENTS.md")
    }

    fn assert_result(&self, payload: &[u8], lock: &[u8]) {
        assert_eq!(
            fs::read(self.scope.join("packages/fixture/data")).unwrap(),
            payload
        );
        assert_eq!(fs::read(self.live_skill()).unwrap(), payload);
        assert_eq!(
            fs::read(self.scope.join("packages/.pkg-admissions/fixture.json")).unwrap(),
            payload
        );
        assert_eq!(fs::read(self.admin.join("noko-lock.json")).unwrap(), lock);
        let packages = self.scope.join("packages");
        assert!(!packages.join(JOURNAL_NAME).exists());
        for parent in [&packages, &self.project, &self.skill_dir(), &self.admin] {
            assert!(fs::read_dir(parent).unwrap().all(|entry| {
                let entry = entry.unwrap().file_name();
                !entry.to_str().unwrap().starts_with(".noko-")
            }));
        }
    }
}

fn prepare(roots: &TransactionRoots<'_>, before: &[u8], after: &[u8]) -> (Record, HashSet<String>) {
    let id = uuid::Uuid::new_v4().to_string();
    roots
        .lock
        .write_atomic("noko-lock.json", before, 0o600)
        .unwrap();
    let mut targets = vec![
        Target {
            kind: TargetKind::Package,
            live_path: "packages/fixture".into(),
            backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
            before_digest: None,
            after_digest: None,
        },
        Target {
            kind: TargetKind::Receipt,
            live_path: "packages/.pkg-admissions/fixture.json".into(),
            backup_path: format!("packages/.pkg-admissions/.noko-receipt-backup-{id}/fixture.json"),
            before_digest: None,
            after_digest: None,
        },
        Target {
            kind: TargetKind::Skill,
            live_path: ".txn-skill/agents/rules".into(),
            backup_path: format!(".txn-skill/agents/.noko-skill-backup-{id}/rules"),
            before_digest: None,
            after_digest: None,
        },
    ];
    let allowed = targets
        .iter()
        .map(|target| target.live_path.clone())
        .collect();
    for target in &mut targets {
        let p = resolve_target(roots.scope, roots.skill_scope, &id, target, &allowed).unwrap();
        if p.kind == FileKind::Directory {
            p.parent.mkdir_at(&p.live, 0o700).unwrap();
            p.parent.mkdir_at(&p.stage, 0o700).unwrap();
            p.parent
                .write_atomic(&format!("{}/data", p.live), b"before", 0o600)
                .unwrap();
            p.parent
                .write_atomic(&format!("{}/data", p.stage), b"after", 0o600)
                .unwrap();
        } else {
            p.parent.write_atomic(&p.live, b"before", 0o600).unwrap();
            p.parent.write_atomic(&p.stage, b"after", 0o600).unwrap();
        }
        target.before_digest = observe_target(&p.parent, &p.live).unwrap();
        target.after_digest = observe_target(&p.parent, &p.stage).unwrap();
    }
    let mut record = Record {
        transaction_id: id,
        phase: Phase::Preparing,
        db_sync_intent: None,
        lock_changed: before != after,
        before_lock_digest: Some(hash(before)),
        after_lock_digest: hash(after),
        lock_authority: Some(roots.authority().unwrap()),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets,
    };
    let guard = StoreGuard::exclusive(roots.scope.open_dir("packages").unwrap()).unwrap();
    roots
        .bind_flat_authority(&guard, &mut record, &allowed)
        .unwrap();
    (record, allowed)
}

struct FailAtCommit {
    point: FaultPoint,
    writes: AtomicUsize,
    journal: bool,
}

impl FaultHooks for FailAtCommit {
    fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
        if point != self.point {
            return Ok(());
        }
        let matches = if self.journal {
            match point {
                FaultPoint::BeforeRename => path.starts_with(".pkg-txn-prepared-"),
                FaultPoint::AfterRename => path == JOURNAL_NAME,
                _ => false,
            }
        } else {
            match point {
                FaultPoint::BeforeRename => path.starts_with(".noko-lock-stage-"),
                FaultPoint::AfterRename => path == "noko-lock.json",
                _ => false,
            }
        };
        let index = match (self.journal, point) {
            (true, _) => 2,
            // The same stage leaf is first created, then moved into the live lock.
            (false, FaultPoint::BeforeRename) => 1,
            (false, _) => 0,
        };
        if matches && self.writes.fetch_add(1, Ordering::Relaxed) == index {
            return Err(FsafeError::FaultInjected(point, path.into()));
        }
        Ok(())
    }
}

#[test]
fn unchanged_lock_mixed_reopens_on_either_side_of_journal_commit() {
    let lock_bytes = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
    for (point, expected, phase) in [
        (
            FaultPoint::BeforeRename,
            b"before".as_slice(),
            Phase::ApplyingTrees,
        ),
        (
            FaultPoint::AfterRename,
            b"after".as_slice(),
            Phase::Committed,
        ),
    ] {
        let f = Fixture::new();
        let scope = Root::open(&f.scope, true, None).unwrap();
        let admin = Root::open(&f.admin, true, None).unwrap();
        let roots = f.roots(&scope, &admin);
        let (mut record, allowed) = prepare(&roots, lock_bytes, lock_bytes);
        let failable = Root::open(
            &f.scope.join("packages"),
            true,
            Some(Arc::new(FailAtCommit {
                point,
                writes: AtomicUsize::new(0),
                journal: true,
            })),
        )
        .unwrap();
        let guard = StoreGuard::exclusive(failable).unwrap();
        assert!(execute(&guard, &roots, &mut record, &allowed, lock_bytes, None).is_err());
        assert_eq!(
            pkgtxn::decode(&journal_bytes(&guard).unwrap().unwrap(), &allowed)
                .unwrap()
                .phase,
            phase
        );
        drop(guard);
        let stable = StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
        recover(&stable, &roots, &allowed).unwrap();
        recover(&stable, &roots, &allowed).unwrap();
        f.assert_result(expected, lock_bytes);
    }
}

#[test]
fn mixed_changed_lock_reopens_on_either_side_of_administrative_swap() {
    let old = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
    let new = [b" \n".as_slice(), old].concat();
    for (point, expected, selected_lock) in [
        (
            FaultPoint::BeforeRename,
            b"before".as_slice(),
            old.as_slice(),
        ),
        (FaultPoint::AfterRename, b"after".as_slice(), new.as_slice()),
    ] {
        let f = Fixture::new();
        let scope = Root::open(&f.scope, true, None).unwrap();
        let admin = Root::open(&f.admin, true, None).unwrap();
        let roots = f.roots(&scope, &admin);
        let (mut record, allowed) = prepare(&roots, old, &new);
        let failing_admin = Root::open(
            &f.admin,
            true,
            Some(Arc::new(FailAtCommit {
                point,
                writes: AtomicUsize::new(0),
                journal: false,
            })),
        )
        .unwrap();
        let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
        assert!(
            execute(
                &guard,
                &f.roots(&scope, &failing_admin),
                &mut record,
                &allowed,
                &new,
                None,
            )
            .is_err()
        );
        assert_eq!(
            pkgtxn::decode(&journal_bytes(&guard).unwrap().unwrap(), &allowed)
                .unwrap()
                .phase,
            Phase::CommittingLock
        );
        assert_eq!(
            fs::read(f.admin.join("noko-lock.json")).unwrap(),
            selected_lock
        );
        drop(guard);
        let stable = StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
        recover(&stable, &roots, &allowed).unwrap();
        recover(&stable, &roots, &allowed).unwrap();
        f.assert_result(expected, selected_lock);
    }
}

#[test]
fn prepared_mixed_restart_rejects_rebound_codex_and_admin_parents() {
    let f = Fixture::new();
    let original_codex = f.project.join("codex-original");
    let alternate_codex = f.project.join("codex-alternate");
    fs::create_dir_all(original_codex.join("skills")).unwrap();
    fs::create_dir_all(alternate_codex.join("skills")).unwrap();
    let scope = Root::open(&f.scope, true, None).unwrap();
    let admin = Root::open(&f.admin, true, None).unwrap();
    let store = |codex_home| SkillScope::User {
        home_directory: &f.project,
        codex_home: Some(codex_home),
    };
    let original = TransactionRoots::new(&scope, &admin, LockSelector::Canonical)
        .with_skill_scope(store(&original_codex));
    let selected = LockFile::default().canonical_bytes().unwrap();
    admin
        .write_atomic(original.name(), &selected, 0o600)
        .unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let mut targets = vec![
        Target {
            kind: TargetKind::Package,
            live_path: "packages/fixture".into(),
            backup_path: format!("packages/.noko-pkg-backup-{id}/fixture"),
            before_digest: None,
            after_digest: None,
        },
        Target {
            kind: TargetKind::Skill,
            live_path: ".txn-skill/codex/tool".into(),
            backup_path: format!(".txn-skill/codex/.noko-skill-backup-{id}/tool"),
            before_digest: None,
            after_digest: None,
        },
    ];
    let allowed = targets
        .iter()
        .map(|target| target.live_path.clone())
        .collect();
    let mut staged = Vec::new();
    for target in &mut targets {
        let layout = resolve_target(&scope, original.skill_scope, &id, target, &allowed).unwrap();
        layout.parent.mkdir_at(&layout.stage, 0o700).unwrap();
        layout
            .parent
            .write_atomic(&format!("{}/data", layout.stage), b"staged", 0o600)
            .unwrap();
        target.after_digest = observe_target(&layout.parent, &layout.stage).unwrap();
        staged.push(layout.parent_path.join(&layout.stage));
    }
    let mut record = Record {
        transaction_id: id,
        phase: Phase::Preparing,
        db_sync_intent: None,
        lock_changed: false,
        before_lock_digest: Some(hash(&selected)),
        after_lock_digest: hash(&selected),
        lock_authority: Some(original.authority().unwrap()),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets,
    };
    let packages = f.scope.join("packages");
    let guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    original
        .bind_flat_authority(&guard, &mut record, &allowed)
        .unwrap();
    persist_journal(&guard, &record, &allowed).unwrap();
    let journal = fs::read(packages.join(JOURNAL_NAME)).unwrap();
    let stage_inode = fs::metadata(&staged[0]).unwrap().ino();
    drop(guard);

    let reopen = || StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
    let alternate = TransactionRoots::new(&scope, &admin, LockSelector::Canonical)
        .with_skill_scope(store(&alternate_codex));
    assert!(recover(&reopen(), &alternate, &allowed).is_err());
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
    assert_eq!(fs::metadata(&staged[0]).unwrap().ino(), stage_inode);
    assert!(staged[1].is_dir());
    assert_eq!(
        fs::read_dir(alternate_codex.join("skills"))
            .unwrap()
            .count(),
        0
    );

    let parent = original_codex.join("skills");
    let moved = original_codex.join("moved");
    fs::rename(&parent, &moved).unwrap();
    fs::create_dir(&parent).unwrap();
    assert!(recover(&reopen(), &original, &allowed).is_err());
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
    assert_eq!(fs::metadata(&staged[0]).unwrap().ino(), stage_inode);
    assert!(moved.join(staged[1].file_name().unwrap()).is_dir());
    assert_eq!(fs::read_dir(&parent).unwrap().count(), 0);
    fs::remove_dir(&parent).unwrap();
    fs::rename(&moved, &parent).unwrap();

    let moved_admin = f.admin.with_file_name("admin-moved");
    fs::rename(&f.admin, &moved_admin).unwrap();
    fs::create_dir(&f.admin).unwrap();
    let substitute = Root::open(&f.admin, true, None).unwrap();
    substitute
        .write_atomic("noko-lock.json", &selected, 0o600)
        .unwrap();
    let substituted_roots = TransactionRoots::new(&scope, &substitute, LockSelector::Canonical)
        .with_skill_scope(store(&original_codex));
    assert!(recover(&reopen(), &substituted_roots, &allowed).is_err());
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
    assert_eq!(fs::metadata(&staged[0]).unwrap().ino(), stage_inode);
    assert!(staged[1].is_dir());
    assert_eq!(fs::read(f.admin.join("noko-lock.json")).unwrap(), selected);
    fs::remove_dir_all(&f.admin).unwrap();
    fs::rename(moved_admin, &f.admin).unwrap();

    let flock = packages.join(".packages.lock");
    let retained = packages.join("cloned-flock");
    fs::rename(&flock, &retained).unwrap();
    let changed_guard = StoreGuard::exclusive(scope.open_dir("packages").unwrap()).unwrap();
    assert_ne!(
        changed_guard.lock_identity().ino,
        fs::metadata(&retained).unwrap().ino()
    );
    assert!(recover(&changed_guard, &original, &allowed).is_err());
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
    assert_eq!(fs::metadata(&staged[0]).unwrap().ino(), stage_inode);
    assert!(staged[1].is_dir());
    drop(changed_guard);
    fs::remove_file(flock).unwrap();
    fs::rename(retained, packages.join(".packages.lock")).unwrap();

    recover(&reopen(), &original, &allowed).unwrap();
    assert!(!packages.join(JOURNAL_NAME).exists());
    assert!(staged.iter().all(|entry| !entry.exists()));
    assert_eq!(fs::read(f.admin.join("noko-lock.json")).unwrap(), selected);
}

#[test]
fn committed_mixed_restart_refuses_nonprivate_or_linked_live_receipt_without_mutation() {
    let bytes = LockFile::default().canonical_bytes().unwrap();
    let f = Fixture::new();
    let scope = Root::open(&f.scope, true, None).unwrap();
    let admin = Root::open(&f.admin, true, None).unwrap();
    let roots = f.roots(&scope, &admin);
    let (mut record, allowed) = prepare(&roots, &bytes, &bytes);
    let packages = f.scope.join("packages");
    let failable = Root::open(
        &packages,
        true,
        Some(Arc::new(FailAtCommit {
            point: FaultPoint::AfterRename,
            writes: AtomicUsize::new(0),
            journal: true,
        })),
    )
    .unwrap();
    let guard = StoreGuard::exclusive(failable).unwrap();
    assert!(execute(&guard, &roots, &mut record, &allowed, &bytes, None).is_err());
    let journal = journal_bytes(&guard).unwrap().unwrap();
    assert_eq!(
        pkgtxn::decode(&journal, &allowed).unwrap().phase,
        Phase::Committed
    );
    drop(guard);

    let reopen = || StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
    let receipt = packages.join(".pkg-admissions/fixture.json");
    let live = packages.join("fixture/data");
    let package_layout = resolve_target(
        &scope,
        roots.skill_scope,
        &record.transaction_id,
        &record.targets[0],
        &allowed,
    )
    .unwrap();
    let backup = packages.join(&package_layout.backup).join("data");
    let old_backup = fs::metadata(&backup).unwrap().ino();
    for mode in [0o644, 0o700] {
        fs::set_permissions(&receipt, fs::Permissions::from_mode(mode)).unwrap();
        assert!(recover(&reopen(), &roots, &allowed).is_err());
        assert_eq!(fs::metadata(&backup).unwrap().ino(), old_backup);
        assert_eq!(fs::read(&backup).unwrap(), b"before");
        assert_eq!(fs::read(&live).unwrap(), b"after");
        assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
        assert_eq!(fs::read(&receipt).unwrap(), b"after");
    }
    fs::set_permissions(&receipt, fs::Permissions::from_mode(0o600)).unwrap();
    let hardlink = f.project.join("external-receipt");
    fs::hard_link(&receipt, &hardlink).unwrap();
    assert!(recover(&reopen(), &roots, &allowed).is_err());
    assert_eq!(fs::metadata(&backup).unwrap().ino(), old_backup);
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
    assert_eq!(fs::read(&hardlink).unwrap(), b"after");
    fs::remove_file(hardlink).unwrap();
    recover(&reopen(), &roots, &allowed).unwrap();
    f.assert_result(b"after", &bytes);
}

#[test]
fn public_install_rejects_skill_parent_nested_in_package_before_creating_any_target() {
    use crate::{
        integrity::inspect_package,
        manifest::INTEGRITY_FORMAT,
        materialize,
        package_store::{InstallSource, OperationOptions, PackageStore, StoreConfig, StoreError},
    };

    let f = Fixture::new();
    let scope = Root::open(&f.scope, true, None).unwrap();
    let packages = scope.open_dir("packages").unwrap();
    drop(StoreGuard::exclusive(packages.open_dir("").unwrap()).unwrap());
    let live = f.scope.join("packages/fixture");
    let admin = Root::open(&f.admin, true, None).unwrap();
    let initial_admin = admin.names_at("").unwrap();
    let initial_store = packages.names_at("").unwrap();
    let source = f.project.join("source");
    fs::create_dir_all(source.join("recipe")).unwrap();
    fs::write(source.join("recipe/SKILL.md"), b"# Local fixture").unwrap();
    fs::write(
        source.join("workflow.json"),
        br#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let manifest = source.join("noko-package.json");
    let mut metadata = serde_json::json!({
        "name": "fixture",
        "version": "1.0.0",
        "workflow": "workflow.json",
        "skills": [{"vendor":"codex","name":"tool","sourcePath":"recipe/SKILL.md"}],
        "integrity": {
            "algorithm": "sha256",
            "format": INTEGRITY_FORMAT,
            "digest": format!("sha256:{}", "0".repeat(64))
        }
    });
    fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
    metadata["integrity"]["digest"] = inspect_package(&source).unwrap().digest().into();
    fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
    let materialized = materialize::source(&source, &f.project, None).unwrap();
    let sources = [InstallSource {
        materialized: &materialized,
        expected_digest: materialized.inspection().digest(),
        branch: None,
    }];

    let config = StoreConfig::with_lockfile_root(f.scope.clone(), f.admin.clone());
    for nested in [&live, &live.with_file_name("FIXTURE")] {
        let conflicting = PackageStore::new(
            config.clone(),
            SkillScope::User {
                home_directory: &f.project,
                codex_home: Some(nested),
            },
        );
        assert!(matches!(
            conflicting.install(&sources, OperationOptions::default(), |_| false),
            Err(StoreError::Transaction(_))
        ));
        assert_eq!(packages.names_at("").unwrap(), initial_store);
        assert_eq!(admin.names_at("").unwrap(), initial_admin);
        assert!(!nested.exists());
        assert!(!f.scope.join("packages/.pkg-txn.json").exists());
    }

    let separate_codex = f.project.join("separate-codex");
    let valid = PackageStore::new(
        config,
        SkillScope::User {
            home_directory: &f.project,
            codex_home: Some(&separate_codex),
        },
    );
    valid
        .install(&sources, OperationOptions::default(), |_| false)
        .unwrap();
    assert_eq!(
        fs::read(separate_codex.join("skills/tool/SKILL.md")).unwrap(),
        b"# Local fixture"
    );
    assert!(live.join("workflow.json").is_file());
}

struct AssemblyFault {
    count: AtomicUsize,
    stop_after: usize,
}

impl FaultHooks for AssemblyFault {
    fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
        if point == FaultPoint::AfterRename
            && path == JOURNAL_NAME
            && self.count.fetch_add(1, Ordering::Relaxed) == self.stop_after
        {
            return Err(FsafeError::FaultInjected(point, path.into()));
        }
        Ok(())
    }
}

fn project_skill(f: &Fixture) -> SkillScope<'_> {
    SkillScope::Project {
        working_directory: &f.project,
    }
}

fn public_store(f: &Fixture) -> crate::package_store::PackageStore<'_> {
    let config =
        crate::package_store::StoreConfig::with_lockfile_root(f.scope.clone(), f.admin.clone());
    crate::package_store::PackageStore::new(config, project_skill(f))
}

const UNRELATED_ASSEMBLY: &str = ".noko-pkg-stage-00000000-0000-4000-8000-000000000001";

fn build_mixed_batch(f: &Fixture) -> (crate::package_store::StagedBatch, Vec<u8>) {
    use crate::{
        install_plan::Candidate,
        integrity::inspect_package,
        manifest::INTEGRITY_FORMAT,
        materialize,
        package_store::{
            StageInput, StageMode, StageOptions, StoreConfig, prepare_exclusive_pinned,
            stage_upserts_with_lock_root,
        },
        scanner::{ContainerRequest, Mode},
    };
    let source = f.project.join("source");
    fs::create_dir_all(source.join("recipe")).unwrap();
    fs::write(source.join("recipe/AGENTS.md"), b"# Package recipe").unwrap();
    fs::write(
        source.join("workflow.json"),
        br#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let manifest = source.join("noko-package.json");
    let mut metadata = serde_json::json!({
        "name":"fixture",
        "version":"1.0.0",
        "workflow":"workflow.json",
        "skills":[{"vendor":"agents","name":"rules","sourcePath":"recipe/AGENTS.md"}],
        "integrity":{
            "algorithm":"sha256",
            "format":INTEGRITY_FORMAT,
            "digest":format!("sha256:{}", "0".repeat(64))
        }
    });
    fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
    metadata["integrity"]["digest"] = inspect_package(&source).unwrap().digest().into();
    fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
    let materialized = materialize::source(&source, &f.project, None).unwrap();
    let candidates = [Candidate {
        registry: None,
        inspection: materialized.inspection(),
        source: materialized.source().clone(),
        branch: None,
        expected_digest: materialized.inspection().digest(),
    }];
    let config = StoreConfig::with_lockfile_root(f.scope.clone(), f.admin.clone());
    let (batch, lock) = prepare_exclusive_pinned(
        &config,
        |_, _, _| unreachable!(),
        |scope, lock, guard, selected| {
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
                    skill_scope: project_skill(f),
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
    fs::remove_dir_all(source).unwrap();
    (batch, lock)
}

fn real_mixed_assembly(f: &Fixture, crash_after: usize) -> (Record, HashSet<String>) {
    let (batch, lock) = build_mixed_batch(f);
    let scope = Root::open(&f.scope, true, None).unwrap();
    let admin = Root::open(&f.admin, true, None).unwrap();
    let roots = f.roots(&scope, &admin);
    let packages = scope.open_dir("packages").unwrap();
    let own_copy = format!(".noko-pkg-stage-{}", batch.transaction_id);
    packages
        .copy_tree(&own_copy, &packages, UNRELATED_ASSEMBLY)
        .unwrap();
    let unrelated = packages.stat_at(UNRELATED_ASSEMBLY).unwrap();
    let guard = interrupt_journal(f, crash_after);
    assert!(publish_batch(&guard, &roots, &batch, &HashSet::new(), &lock).is_err());
    assert_eq!(packages.stat_at(UNRELATED_ASSEMBLY).unwrap(), unrelated);
    let bytes = journal_bytes(&guard).unwrap().unwrap();
    let (record, claimed) = pkgtxn::inspect(&bytes).unwrap();
    assert_eq!(record.assembly, batch.assembly);
    (record, claimed)
}

fn interrupt_journal(f: &Fixture, index: usize) -> StoreGuard {
    let root = Root::open(
        &f.scope.join("packages"),
        true,
        Some(Arc::new(AssemblyFault {
            count: AtomicUsize::new(0),
            stop_after: index,
        })),
    )
    .unwrap();
    StoreGuard::exclusive_existing(root).unwrap()
}

#[test]
fn public_recovery_rejects_substituted_assembly_and_retires_exact_sources() {
    use crate::package_store::StoreError;

    let f = Fixture::new();
    let (record, _) = real_mixed_assembly(&f, 0);
    assert_eq!(record.phase, Phase::Preparing);
    let packages = f.scope.join("packages");
    let root = Root::open(&packages, true, None).unwrap();
    let package_name = format!(".noko-pkg-stage-{}", record.transaction_id);
    let skill_name = format!(".noko-skill-stage-{}", record.transaction_id);
    let journal = fs::read(packages.join(JOURNAL_NAME)).unwrap();
    let before = root.names_at("").unwrap();
    let store = public_store(&f);
    assert!(matches!(
        store.read::<()>(false, |_, _, _, _| unreachable!()),
        Err(StoreError::PendingPackageTransaction)
    ));
    for source in [&package_name, &skill_name] {
        let original = packages.join(source);
        let retained = packages.join("retained-original");
        let expected = observe_target(&root, source).unwrap();
        fs::rename(&original, &retained).unwrap();
        root.copy_tree("retained-original", &root, source).unwrap();
        assert_eq!(observe_target(&root, source).unwrap(), expected);
        assert_ne!(
            fs::metadata(&retained).unwrap().ino(),
            fs::metadata(&original).unwrap().ino()
        );
        assert!(matches!(
            store.read::<()>(true, |_, _, _, _| unreachable!()),
            Err(StoreError::AmbiguousPackageTransaction)
        ));
        assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
        assert!(before.iter().all(|name| packages.join(name).exists()));
        assert!(!f.live_skill().exists());
        assert!(!packages.join("fixture").exists());
        root.remove_sealed_tree(source).unwrap();
        fs::rename(retained, original).unwrap();
    }
    let recipe = packages.join(&package_name).join("fixture/workflow.json");
    let original = fs::read(&recipe).unwrap();
    fs::write(&recipe, b"changed source on the original inode").unwrap();
    assert!(matches!(
        store.read::<()>(true, |_, _, _, _| unreachable!()),
        Err(StoreError::AmbiguousPackageTransaction)
    ));
    assert_eq!(root.names_at("").unwrap(), before);
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), journal);
    fs::write(&recipe, original).unwrap();

    store
        .read(true, |_, _, _, after| {
            assert!(after.selected_bytes.is_none());
            Ok(())
        })
        .unwrap();
    assert!(!packages.join(&package_name).exists());
    assert!(!packages.join(&skill_name).exists());
    assert!(
        packages
            .join(UNRELATED_ASSEMBLY)
            .join("fixture/workflow.json")
            .is_file()
    );
    assert!(!packages.join(JOURNAL_NAME).exists());
    assert!(!packages.join("fixture").exists());
    assert!(!f.live_skill().exists());
    assert_eq!(fs::read_dir(&f.admin).unwrap().count(), 0);
}

#[test]
fn public_reopen_finishes_partially_retired_assembly_without_live_recipe() {
    let f = Fixture::new();
    let live_skill = f.live_skill();
    fs::write(&live_skill, b"user's original skill").unwrap();
    let inode = fs::metadata(&live_skill).unwrap().ino();
    let (record, allowed) = real_mixed_assembly(&f, 1);
    assert_eq!(record.phase, Phase::ApplyingTrees);
    let scope = Root::open(&f.scope, true, None).unwrap();
    let admin = Root::open(&f.admin, true, None).unwrap();
    let roots = f.roots(&scope, &admin);
    // The target inode seal is published before the assembly retirement checkpoint.
    let guard = interrupt_journal(&f, 1);
    assert!(recover(&guard, &roots, &allowed).is_err());
    let bytes = journal_bytes(&guard).unwrap().unwrap();
    let (settled, _) = pkgtxn::inspect(&bytes).unwrap();
    assert!(settled.assembly_retiring());
    let stage_name = format!(".noko-lock-stage-{}.json", settled.transaction_id);
    assert!(f.admin.join(&stage_name).is_file());
    let packages = f.scope.join("packages");
    let package_stage = format!(".noko-pkg-stage-{}", settled.transaction_id);
    let retired = format!(".noko-pkg-assembly-retired-{}", settled.transaction_id);
    let skill_stage = format!(".noko-skill-stage-{}", settled.transaction_id);
    let skill_retired = format!(".noko-skill-assembly-retired-{}", settled.transaction_id);
    guard
        .root()
        .rename_exclusive(&skill_stage, &skill_retired)
        .unwrap();
    guard.root().sync_dir(SyncMode::FullBarrier).unwrap();
    guard.root().remove_sealed_tree(&skill_retired).unwrap();
    guard.root().sync_dir(SyncMode::FullBarrier).unwrap();
    guard
        .root()
        .rename_exclusive(&package_stage, &retired)
        .unwrap();
    guard.root().sync_dir(SyncMode::FullBarrier).unwrap();
    guard
        .root()
        .unlink_at(&format!("{retired}/fixture/noko-package.json"))
        .unwrap();
    drop(guard);

    let store = public_store(&f);
    let package_root = scope.open_dir("packages").unwrap();
    package_root
        .rename_exclusive(&retired, "retained-retired")
        .unwrap();
    package_root
        .copy_tree("retained-retired", &package_root, &retired)
        .unwrap();
    assert!(matches!(
        store.read::<()>(true, |_, _, _, _| unreachable!()),
        Err(crate::package_store::StoreError::AmbiguousPackageTransaction)
    ));
    assert_eq!(fs::read(packages.join(JOURNAL_NAME)).unwrap(), bytes);
    assert!(f.admin.join(&stage_name).is_file());
    assert!(packages.join(&retired).is_dir());
    package_root.remove_sealed_tree(&retired).unwrap();
    package_root
        .rename_exclusive("retained-retired", &retired)
        .unwrap();

    store
        .read(true, |_, _, _, after| {
            assert!(after.selected_bytes.is_none());
            Ok(())
        })
        .unwrap();
    assert!(!packages.join(retired).exists());
    assert!(!packages.join(&package_stage).exists());
    assert!(
        !packages
            .join(format!(".noko-skill-stage-{}", settled.transaction_id))
            .exists()
    );
    assert!(
        packages
            .join(UNRELATED_ASSEMBLY)
            .join("fixture/workflow.json")
            .is_file()
    );
    assert!(!packages.join(JOURNAL_NAME).exists());
    assert!(!packages.join("fixture").exists());
    assert!(!packages.join(".pkg-admissions/fixture.json").exists());
    assert!(!f.admin.join(&stage_name).exists());
    assert_eq!(fs::read(&live_skill).unwrap(), b"user's original skill");
    assert_eq!(fs::metadata(&live_skill).unwrap().ino(), inode);
}

struct FailBeforeJournalUnlink;

impl FaultHooks for FailBeforeJournalUnlink {
    fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
        if point == FaultPoint::BeforeLeafOpen && path == JOURNAL_NAME {
            return Err(FsafeError::FaultInjected(point, path.into()));
        }
        Ok(())
    }
}

#[test]
fn mixed_commit_survives_an_interruption_at_final_journal_unlink() {
    let old = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
    let new = [b" \n".as_slice(), old].concat();
    let f = Fixture::new();
    let scope = Root::open(&f.scope, true, None).unwrap();
    let admin = Root::open(&f.admin, true, None).unwrap();
    let roots = f.roots(&scope, &admin);
    let (mut record, allowed) = prepare(&roots, old, &new);
    let layouts = resolve_targets(&roots, &record, &allowed).unwrap();
    let failing_packages = Root::open(
        &f.scope.join("packages"),
        true,
        Some(Arc::new(FailBeforeJournalUnlink)),
    )
    .unwrap();
    let guard = StoreGuard::exclusive_existing(failing_packages).unwrap();
    assert!(execute(&guard, &roots, &mut record, &allowed, &new, None).is_err());
    let journal = journal_bytes(&guard).unwrap().unwrap();
    let settled = pkgtxn::decode(&journal, &allowed).unwrap();
    assert_eq!(settled.phase, Phase::Committed);
    assert!(settled.target_retirement.is_some());
    assert_eq!(fs::read(f.admin.join("noko-lock.json")).unwrap(), new);
    for target in layouts {
        for reserved in [
            &target.layout.stage,
            &target.layout.backup,
            &target.layout.discard,
        ] {
            assert!(
                matches!(target.layout.parent.stat_at(reserved), Err(error) if missing(&error))
            );
        }
    }
    assert_eq!(fs::read_dir(&f.admin).unwrap().count(), 1);
    let lock_identity = guard.lock_identity();
    drop(guard);

    let guard = StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
    assert_eq!(guard.lock_identity(), lock_identity);
    recover(&guard, &roots, &allowed).unwrap();
    assert!(journal_bytes(&guard).unwrap().is_none());
    drop(guard);
    let guard = StoreGuard::exclusive_existing(scope.open_dir("packages").unwrap()).unwrap();
    recover(&guard, &roots, &allowed).unwrap();
    assert_eq!(guard.lock_identity(), lock_identity);
    f.assert_result(b"after", &new);
}
