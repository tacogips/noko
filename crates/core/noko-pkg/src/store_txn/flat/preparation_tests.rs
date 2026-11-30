use super::*;

use crate::{install_plan::PlanError, package_store::StoreError};
use std::{path::Path, process::Command};

const FIXTURE_MARKER: &str = ".noko-test-stop-before-preparing";
const FIXTURE_TRANSACTION_ID: &str = ".noko-test-preparation-transaction-id";

#[derive(Clone, Copy)]
enum StopBoundary {
    BeforeJournalPublication,
    BeforeJournalWrite,
}

impl StopBoundary {
    fn marker(self) -> &'static [u8] {
        match self {
            Self::BeforeJournalPublication => b"before-publication",
            Self::BeforeJournalWrite => b"before-write",
        }
    }

    fn exit_code(self) -> i32 {
        match self {
            Self::BeforeJournalPublication => 71,
            Self::BeforeJournalWrite => 72,
        }
    }
}

impl FaultHooks for StopBoundary {
    fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
        let stop = match self {
            Self::BeforeJournalPublication => {
                point == FaultPoint::BeforeRename && path.starts_with(".pkg-txn-prepared-")
            }
            Self::BeforeJournalWrite => point == FaultPoint::BeforeLeafOpen && path == "journal",
        };
        if stop {
            std::process::exit(self.exit_code());
        }
        Ok(())
    }
}

#[test]
fn child_stops_before_preparing() {
    let base = std::env::current_dir().unwrap();
    let marker = match fs::read(base.join(FIXTURE_MARKER)) {
        Ok(marker) => marker,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
        Err(error) => panic!("read subprocess fixture marker: {error}"),
    };
    let boundary = match marker.as_slice() {
        b"before-publication" => StopBoundary::BeforeJournalPublication,
        b"before-write" => StopBoundary::BeforeJournalWrite,
        _ => panic!("unexpected subprocess fixture marker"),
    };
    let fixture = Fixture {
        _temporary: None,
        scope: base.join("scope"),
        admin: base.join("admin"),
        project: base.join("project"),
    };
    let (batch, lock) = build_mixed_batch(&fixture);
    fs::write(
        base.join(FIXTURE_TRANSACTION_ID),
        batch.transaction_id.to_string(),
    )
    .unwrap();
    let scope = Root::open(&fixture.scope, true, None).unwrap();
    let admin = Root::open(&fixture.admin, true, None).unwrap();
    let roots = fixture.roots(&scope, &admin);
    let packages = Root::open(
        &fixture.scope.join("packages"),
        true,
        Some(Arc::new(boundary)),
    )
    .unwrap();
    let guard = StoreGuard::exclusive_existing(packages).unwrap();
    let result = publish_batch(&guard, &roots, &batch, &HashSet::new(), &lock);
    panic!("fixture missed the journal publication boundary: {result:?}");
}

fn inode(path: &Path) -> u64 {
    fs::metadata(path).unwrap().ino()
}

#[test]
fn public_writer_reclaims_preparing_scratch_after_process_exit() {
    assert_writer_reclaims_scratch(StopBoundary::BeforeJournalPublication);
}

#[test]
fn public_writer_reclaims_scratch_before_journal_bytes_exist() {
    assert_writer_reclaims_scratch(StopBoundary::BeforeJournalWrite);
}

fn assert_writer_reclaims_scratch(boundary: StopBoundary) {
    let fixture = Fixture::new();
    let packages = fixture.scope.join("packages");
    let live_package = packages.join("fixture");
    let live_payload = live_package.join("before");
    let live_skill = fixture.project.join("AGENTS.md");
    let selected_lock = fixture.admin.join("noko-lock.json");
    let foreign = fixture
        .project
        .join(".noko-target-transfer-00000000-0000-4000-8000-000000000001");
    let lock_bytes = b" {\n\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
    fs::create_dir(&live_package).unwrap();
    let preimages: [(&Path, &[u8]); 4] = [
        (&live_payload, b"previous package"),
        (&live_skill, b"previous skill"),
        (&selected_lock, lock_bytes),
        (&foreign, b"unrelated scratch spelling"),
    ];
    for (path, bytes) in preimages {
        fs::write(path, bytes).unwrap();
    }
    let original_inodes = preimages.map(|(path, _)| inode(path));
    let package_inode = inode(&live_package);
    let scratch = match boundary {
        StopBoundary::BeforeJournalPublication => spawn_stopped_before_preparing(&fixture),
        StopBoundary::BeforeJournalWrite => spawn_stopped_before_journal_write(&fixture),
    };

    let store = public_store(&fixture);
    for _ in 0..2 {
        assert!(matches!(
            store.remove("absent"),
            Err(StoreError::Plan(PlanError::Invalid(name))) if name == "absent"
        ));
        for ((path, bytes), expected_inode) in preimages.into_iter().zip(original_inodes) {
            assert_eq!(inode(path), expected_inode);
            assert_eq!(fs::read(path).unwrap(), bytes);
        }
        assert_eq!(inode(&live_package), package_inode);
        assert!(!packages.join(JOURNAL_NAME).exists());
        let leaked: Vec<_> = scratch.iter().filter(|path| path.exists()).collect();
        assert!(
            leaked.is_empty(),
            "preparation scratch survived: {leaked:?}"
        );
    }
}

fn run_stopping_subprocess(fixture: &Fixture, boundary: StopBoundary) {
    let base = fixture.scope.parent().unwrap();
    fs::write(base.join(FIXTURE_MARKER), boundary.marker()).unwrap();
    let module = module_path!().split_once("::").unwrap().1;
    let child = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            &format!("{module}::child_stops_before_preparing"),
        ])
        .current_dir(base)
        .output()
        .unwrap();
    assert_eq!(
        child.status.code(),
        Some(boundary.exit_code()),
        "{}{}",
        String::from_utf8_lossy(&child.stdout),
        String::from_utf8_lossy(&child.stderr)
    );
}

fn flat_checkpoint(packages: &Path, transaction: &str) -> PathBuf {
    let id = uuid::Uuid::parse_str(transaction).unwrap();
    let checkpoint = packages.join(format!(".noko-flat-checkpoint-{}", id.simple()));
    assert!(checkpoint.is_dir(), "missing checkpoint for {transaction}");
    assert!(checkpoint.join("checkpoint.json").is_file());
    checkpoint
}

fn spawn_stopped_before_journal_write(fixture: &Fixture) -> Vec<PathBuf> {
    run_stopping_subprocess(fixture, StopBoundary::BeforeJournalWrite);
    let packages = fixture.scope.join("packages");
    let package_root = Root::open(&packages, true, None).unwrap();
    let names = package_root.names_at("").unwrap();
    assert!(!packages.join(JOURNAL_NAME).exists());
    assert!(
        !names
            .iter()
            .any(|name| name.starts_with(".pkg-txn-prepared-"))
    );
    let journal_stages: Vec<_> = names
        .iter()
        .filter(|name| name.starts_with(".pkg-txn-stage-"))
        .collect();
    let [journal_stage] = journal_stages.as_slice() else {
        panic!("expected one journal stage, found {journal_stages:?}");
    };
    assert!(package_root.names_at(journal_stage).unwrap().is_empty());

    let id =
        fs::read_to_string(fixture.scope.parent().unwrap().join(FIXTURE_TRANSACTION_ID)).unwrap();
    let mut scratch = vec![
        packages.join(journal_stage),
        flat_checkpoint(&packages, &id),
        packages.join(format!(".noko-pkg-stage-{id}")),
        packages.join(format!(".noko-skill-stage-{id}")),
        fixture.admin.join(format!(".noko-lock-stage-{id}.json")),
        fixture.admin.join(format!(".noko-lock-backup-{id}.json")),
    ];
    for (parent, prefix) in [
        (&packages, format!(".noko-pkg-stage-{id}-")),
        (
            &packages.join(".pkg-admissions"),
            format!(".noko-receipt-stage-{id}-"),
        ),
        (&fixture.project, format!(".noko-skill-stage-{id}-")),
    ] {
        let root = Root::open(parent, true, None).unwrap();
        let names = root.names_at("").unwrap();
        let found: Vec<_> = names
            .iter()
            .filter(|name| name.starts_with(&prefix))
            .collect();
        let [stage] = found.as_slice() else {
            panic!("expected one staged target for {prefix}, found {found:?}");
        };
        scratch.push(parent.join(stage));
    }
    for path in &scratch {
        assert!(path.exists(), "missing genuine stage {}", path.display());
    }
    scratch
}

fn spawn_stopped_before_preparing(fixture: &Fixture) -> Vec<PathBuf> {
    run_stopping_subprocess(fixture, StopBoundary::BeforeJournalPublication);
    let packages = fixture.scope.join("packages");
    assert!(!packages.join(JOURNAL_NAME).exists());
    let scope = Root::open(&fixture.scope, true, None).unwrap();
    let root = scope.open_dir("packages").unwrap();
    let prepared = root
        .names_at("")
        .unwrap()
        .into_iter()
        .find(|name| name.starts_with(".pkg-txn-prepared-"))
        .unwrap();
    let (record, allowed) =
        pkgtxn::inspect(&root.read_file(&prepared, 1024 * 1024).unwrap()).unwrap();
    assert_eq!(record.phase, Phase::Preparing);
    assert_eq!(record.targets.len(), 3);
    let mut scratch = vec![
        packages.join(prepared),
        flat_checkpoint(&packages, &record.transaction_id),
        packages.join(format!(".noko-pkg-stage-{}", record.transaction_id)),
        packages.join(format!(".noko-skill-stage-{}", record.transaction_id)),
    ];
    let (stage_lock, backup_lock) = lock_artifact_names(&record);
    scratch.extend([
        fixture.admin.join(stage_lock),
        fixture.admin.join(backup_lock),
    ]);
    for target in &record.targets {
        let layout = resolve_target(
            &scope,
            Some(project_skill(fixture)),
            &record.transaction_id,
            target,
            &allowed,
        )
        .unwrap();
        scratch.push(layout.parent_path.join(layout.stage));
    }
    for path in &scratch {
        assert!(path.exists(), "missing genuine stage {}", path.display());
    }
    scratch
}

const PREVIOUS_LOCK_BYTES: &[u8] =
    b" {\n\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";

fn seed_live_preimages(fixture: &Fixture) -> [PathBuf; 3] {
    let package = fixture.scope.join("packages/fixture");
    fs::create_dir(&package).unwrap();
    let paths = [
        package.join("before"),
        fixture.project.join("AGENTS.md"),
        fixture.admin.join("noko-lock.json"),
    ];
    for (path, bytes) in paths.iter().zip([
        b"previous package".as_slice(),
        b"previous skill",
        PREVIOUS_LOCK_BYTES,
    ]) {
        fs::write(path, bytes).unwrap();
    }
    paths
}

#[derive(Debug, PartialEq, Eq)]
struct FileSnapshot {
    path: PathBuf,
    inode: u64,
    contents: Option<Vec<u8>>,
}

fn snapshot_files(paths: &[PathBuf]) -> Vec<FileSnapshot> {
    fn record(path: &Path, entries: &mut Vec<FileSnapshot>) {
        let metadata = fs::symlink_metadata(path).unwrap();
        let contents = if metadata.is_file() {
            Some(fs::read(path).unwrap())
        } else {
            assert!(
                metadata.is_dir(),
                "unexpected entry type: {}",
                path.display()
            );
            None
        };
        entries.push(FileSnapshot {
            path: path.to_path_buf(),
            inode: metadata.ino(),
            contents,
        });
        if metadata.is_dir() {
            let mut children: Vec<_> = fs::read_dir(path)
                .unwrap()
                .map(|child| child.unwrap().path())
                .collect();
            children.sort();
            for child in children {
                record(&child, entries);
            }
        }
    }

    let mut entries = Vec::new();
    for path in paths {
        record(path, &mut entries);
    }
    entries
}

#[test]
fn readers_preserve_old_view_and_unpublished_preparing_scratch() {
    assert_readers_ignore_unpublished_scratch(StopBoundary::BeforeJournalPublication);
}

#[test]
fn readers_preserve_old_view_when_journal_stage_is_empty() {
    assert_readers_ignore_unpublished_scratch(StopBoundary::BeforeJournalWrite);
}

fn assert_readers_ignore_unpublished_scratch(boundary: StopBoundary) {
    let fixture = Fixture::new();
    let packages = fixture.scope.join("packages");
    let live = seed_live_preimages(&fixture);
    let old_view = snapshot_files(&live);
    let scratch = match boundary {
        StopBoundary::BeforeJournalPublication => spawn_stopped_before_preparing(&fixture),
        StopBoundary::BeforeJournalWrite => spawn_stopped_before_journal_write(&fixture),
    };
    let old_scratch = snapshot_files(&scratch);
    let store = public_store(&fixture);

    for writable in [false, true] {
        let observed = store
            .read(writable, |_, _, _, current| {
                assert_eq!(snapshot_files(&live), old_view);
                Ok(current.selected_bytes.clone())
            })
            .unwrap();
        assert_eq!(observed.as_deref(), Some(PREVIOUS_LOCK_BYTES));
        assert_eq!(snapshot_files(&scratch), old_scratch);
        assert!(!packages.join(JOURNAL_NAME).exists());
    }

    if matches!(boundary, StopBoundary::BeforeJournalPublication) {
        assert!(matches!(
            store.remove("absent"),
            Err(StoreError::Plan(PlanError::Invalid(name))) if name == "absent"
        ));
        assert_eq!(snapshot_files(&live), old_view);
        assert!(!packages.join(JOURNAL_NAME).exists());
        assert!(scratch.iter().all(|path| !path.exists()));
    }
}

#[test]
fn writer_rejects_preparing_stage_replaced_by_same_content_inode() {
    let fixture = Fixture::new();
    let packages = fixture.scope.join("packages");
    let live = seed_live_preimages(&fixture);
    let scratch = spawn_stopped_before_preparing(&fixture);
    let staged_skill = scratch
        .iter()
        .find(|path| path.parent() == Some(fixture.project.as_path()))
        .unwrap();
    let bytes = fs::read(staged_skill).unwrap();
    let original = fs::metadata(staged_skill).unwrap();
    let moved = fixture.project.join("preserved-staged-skill");
    fs::rename(staged_skill, &moved).unwrap();
    fs::write(staged_skill, &bytes).unwrap();
    fs::set_permissions(staged_skill, original.permissions()).unwrap();
    assert_eq!(inode(&moved), original.ino());
    assert_ne!(inode(staged_skill), original.ino());
    assert_eq!(fs::read(staged_skill).unwrap(), bytes);

    let mut paths = scratch;
    paths.extend(live);
    paths.push(moved);
    let expected = snapshot_files(&paths);

    let store = public_store(&fixture);
    let outcome = store.remove("absent");
    assert!(!packages.join(JOURNAL_NAME).exists());
    let missing: Vec<_> = paths.iter().filter(|path| !path.exists()).collect();
    assert!(
        missing.is_empty(),
        "writer removed replacement or evidence: {missing:?}"
    );
    assert_eq!(snapshot_files(&paths), expected);
    assert!(matches!(
        outcome,
        Err(StoreError::AmbiguousPackageTransaction)
    ));
}

#[test]
fn tampered_preparing_candidate_fails_closed_without_promoting_journal() {
    let fixture = Fixture::new();
    let packages = fixture.scope.join("packages");
    let live_package = packages.join("fixture");
    let live_payload = live_package.join("before");
    let live_skill = fixture.project.join("AGENTS.md");
    let selected_lock = fixture.admin.join("noko-lock.json");
    let lock_bytes = b" {\n\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
    fs::create_dir(&live_package).unwrap();
    let preimages: [(&Path, &[u8]); 3] = [
        (&live_payload, b"previous package"),
        (&live_skill, b"previous skill"),
        (&selected_lock, lock_bytes),
    ];
    for (path, bytes) in preimages {
        fs::write(path, bytes).unwrap();
    }
    let original_inodes = preimages.map(|(path, _)| inode(path));
    let scratch = spawn_stopped_before_preparing(&fixture);

    let prepared_path = &scratch[0];
    fs::write(prepared_path, b"corrupted preparing journal").unwrap();
    let store = public_store(&fixture);
    assert!(matches!(
        store.remove("absent"),
        Err(StoreError::AmbiguousPackageTransaction)
    ));
    assert!(!packages.join(JOURNAL_NAME).exists());
    assert!(prepared_path.exists());
    for ((path, bytes), expected_inode) in preimages.into_iter().zip(original_inodes) {
        assert_eq!(inode(path), expected_inode);
        assert_eq!(fs::read(path).unwrap(), bytes);
    }
}
