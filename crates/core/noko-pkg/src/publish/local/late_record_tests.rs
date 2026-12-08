use super::*;
use crate::{
    github::GitEnvironment,
    integrity::inspect_package,
    publish::{PublishMode, PullRequestRequest, PullRequestTransport, publish_with_registry},
};
use noko_clock::FakeClock;
use noko_fsafe::{FaultHooks, FaultPoint, FsafeError};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{
    cell::RefCell,
    fs,
    future::Future,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

const BEFORE: &[u8] = b"original package content";
const AFTER: &[u8] = b"replacement package content";
const FOREIGN: &[u8] = b"foreign record";
const ORIGINAL_RECORD: &[u8] = b"original trust record";
const ORIGINAL_INDEX: &[u8] = b"original index";
const REVISION: &str = "0123456789abcdef0123456789abcdef01234567";
const URL: &str = "https://github.com/example/registry";

const INDEPENDENT_CHILD: &[u8] = b"invented independent publication fixture";

thread_local! {
    static EMPTY_ROLLBACK_CHILD: RefCell<Option<PathBuf>> = const { RefCell::new(None) };
}

pub(super) fn before_rollback_empty_remove(filename: &str) {
    if filename != "package-cache" {
        return;
    }
    EMPTY_ROLLBACK_CHILD.with(|slot| {
        if let Some(child) = slot.borrow_mut().take() {
            assert!(!child.exists());
            fs::write(&child, INDEPENDENT_CHILD).unwrap();
            assert_eq!(fs::read(child).unwrap(), INDEPENDENT_CHILD);
        }
    });
}

struct RollbackBeforeAdd {
    registry: PathBuf,
}

impl ProcessRunner for RollbackBeforeAdd {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let command = spec.args[2].as_str();
            let cwd = spec.args[1].as_str();
            let stdout = match command {
                "rev-parse" if Path::new(cwd) == self.registry => {
                    return Err(ProcrunError::Unsupported);
                }
                "rev-parse" => format!("{REVISION}\n"),
                "remote" => format!("{URL}\n"),
                "status" => String::new(),
                _ => panic!("fixture must not execute {command}"),
            };
            Ok(RunResult {
                stdout: stdout.into_bytes(),
                ..RunResult::default()
            })
        })
    }
}

#[tokio::test]
async fn public_publish_rollback_preserves_late_independent_child() {
    let fixture = Fixture::new();
    let child = fixture
        .request
        .working_directory
        .join(".noko/package-cache/independent.txt");
    let runner = RollbackBeforeAdd {
        registry: fixture.request.registry_root.clone(),
    };
    EMPTY_ROLLBACK_CHILD.with(|slot| *slot.borrow_mut() = Some(child.clone()));
    let error = crate::publish::publish(
        &fixture.request,
        &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
        &runner,
        &fixture.environment,
        &PreflightOnly::default(),
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    EMPTY_ROLLBACK_CHILD.with(|slot| {
        assert!(
            slot.borrow().is_none(),
            "rollback did not reach the empty-only unlink"
        );
    });
    match error {
        PublishError::Filesystem(FsafeError::Io { source, .. }) => {
            assert!(matches!(source.raw_os_error(),
                Some(errno) if errno == rustix::io::Errno::NOTEMPTY.raw_os_error()
                            || errno == rustix::io::Errno::EXIST.raw_os_error()));
        }
        error => panic!("expected incomplete empty directory cleanup: {error:?}"),
    }
    assert_eq!(
        fs::read(
            fixture
                .request
                .registry_root
                .join("packages/fixture/workflow/payload")
        )
        .unwrap(),
        BEFORE
    );
    assert_eq!(
        fs::read(&child).as_deref().map_err(std::io::Error::kind),
        Ok(INDEPENDENT_CHILD),
        "publication rollback must preserve independently created children"
    );
}

struct RecordCollision {
    when: FaultPoint,
    registry: PathBuf,
    fired: AtomicBool,
    rebind_registry_records: bool,
}

impl FaultHooks for RecordCollision {
    fn at(&self, point: FaultPoint, relative: &str) -> Result<(), FsafeError> {
        if point != self.when
            || !relative.starts_with(".noko-publish-file-stage-")
            || self.fired.swap(true, Ordering::SeqCst)
        {
            return Ok(());
        }
        let live = self.registry.join("packages/fixture/workflow/payload");
        assert_eq!(fs::read(live).unwrap(), AFTER);
        let saved = fs::read_dir(self.registry.join("packages"))
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|entry| {
                entry
                    .file_name()
                    .unwrap()
                    .to_str()
                    .unwrap()
                    .starts_with(".noko-publish-backup-")
            })
            .expect("old package must already be in the backup");
        assert_eq!(fs::read(saved.join("workflow/payload")).unwrap(), BEFORE);
        let records = self.registry.join("registry");
        if self.rebind_registry_records {
            fs::rename(&records, self.registry.join("prior-records")).unwrap();
            fs::create_dir(&records).unwrap();
        } else {
            fs::rename(
                records.join("fixture.json"),
                self.registry.join("prior-record"),
            )
            .unwrap();
        }
        fs::rename(self.registry.join("sentinel"), records.join("fixture.json")).unwrap();
        Ok(())
    }
}

#[derive(Default)]
struct PreflightOnly {
    commands: Mutex<Vec<String>>,
}

impl ProcessRunner for PreflightOnly {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let command = spec.args.get(2).unwrap().as_str();
            self.commands.lock().unwrap().push(command.into());
            let stdout = match command {
                "rev-parse" => format!("{REVISION}\n"),
                "remote" => format!("{URL}\n"),
                "status" => String::new(),
                _ => panic!("failed local publication must not execute {command}"),
            };
            Ok(RunResult {
                stdout: stdout.into_bytes(),
                ..RunResult::default()
            })
        })
    }
}

impl PullRequestTransport for PreflightOnly {
    fn create<'a>(
        &'a self,
        _: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        panic!("failed publication must not create a pull request")
    }
}

fn write_plugin(path: &Path, payload: &[u8]) {
    fs::create_dir_all(path).unwrap();
    fs::write(
        path.join("noko-plugin.toml"),
        b"id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    fs::write(path.join("payload"), payload).unwrap();
}

struct Fixture {
    _temporary: tempfile::TempDir,
    request: PublishRequest,
    environment: GitEnvironment,
    package_inode: u64,
    record_inode: u64,
    sentinel_inode: u64,
    index_inode: u64,
}

impl Fixture {
    fn new() -> Self {
        let temporary = tempfile::tempdir().unwrap();
        let top = temporary.path().canonicalize().unwrap();
        let registry = top.join("registry");
        let working = top.join("working");
        let source = top.join("source");
        let package = registry.join("packages/fixture");
        let records = registry.join("registry");
        fs::create_dir(&working).unwrap();
        fs::create_dir_all(registry.join(".git")).unwrap();
        fs::create_dir(&records).unwrap();
        write_plugin(&package.join("workflow"), BEFORE);
        write_plugin(&source, AFTER);
        let record = records.join("fixture.json");
        let sentinel = registry.join("sentinel");
        let index = registry.join(INDEX_NAME);
        fs::write(&record, ORIGINAL_RECORD).unwrap();
        fs::write(&sentinel, FOREIGN).unwrap();
        fs::write(&index, ORIGINAL_INDEX).unwrap();
        let git = working.join("mock-git");
        fs::write(&git, b"#!/bin/sh\nexit 99\n").unwrap();
        fs::set_permissions(&git, fs::Permissions::from_mode(0o755)).unwrap();
        let request = PublishRequest {
            source: source.clone(),
            working_directory: working,
            registry_root: registry,
            registry_id: "main".into(),
            registry_url: Some(URL.into()),
            dry_run: false,
            yes: true,
            force: true,
            mode: PublishMode::PullRequest,
            branch: "main".into(),
            trusted_digest: Some(inspect_package(&source).unwrap().digest().into()),
            source_revision: Some(REVISION.into()),
        };
        Self {
            _temporary: temporary,
            request,
            environment: GitEnvironment {
                noko_git_executable: Some(git.into_os_string()),
                ..GitEnvironment::default()
            },
            package_inode: fs::metadata(&package).unwrap().ino(),
            record_inode: fs::metadata(&record).unwrap().ino(),
            sentinel_inode: fs::metadata(&sentinel).unwrap().ino(),
            index_inode: fs::metadata(&index).unwrap().ino(),
        }
    }

    async fn collide(&self, when: FaultPoint, rebind_registry_records: bool) -> PublishError {
        let hook = Arc::new(RecordCollision {
            when,
            registry: self.request.registry_root.clone(),
            fired: AtomicBool::new(false),
            rebind_registry_records,
        });
        let registry =
            PinnedRoot::open_from_slash(&self.request.registry_root, false, Some(hook.clone()))
                .unwrap();
        let read_only = PreflightOnly::default();
        let error = publish_with_registry(
            &self.request,
            &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
            &read_only,
            &self.environment,
            &read_only,
            Some(registry),
            &CancellationToken::new(),
        )
        .await
        .unwrap_err();
        assert!(hook.fired.load(Ordering::SeqCst));
        assert_eq!(
            *read_only.commands.lock().unwrap(),
            ["rev-parse", "remote", "remote", "status"]
        );
        let registry = &self.request.registry_root;
        let record = registry.join("registry/fixture.json");
        assert_eq!(fs::read(&record).unwrap(), FOREIGN);
        assert_eq!(fs::metadata(record).unwrap().ino(), self.sentinel_inode);
        let index = registry.join(INDEX_NAME);
        assert_eq!(fs::read(&index).unwrap(), ORIGINAL_INDEX);
        assert_eq!(fs::metadata(index).unwrap().ino(), self.index_inode);
        error
    }
}

#[tokio::test]
async fn late_record_collision_after_package_move_restores_original_package() {
    for point in [FaultPoint::AfterTempWrite, FaultPoint::AfterRename] {
        let f = Fixture::new();
        assert!(matches!(
            f.collide(point, false).await,
            PublishError::Filesystem(FsafeError::IdentityChanged)
        ));
        let registry = &f.request.registry_root;
        let package = registry.join("packages/fixture");
        assert_eq!(fs::read(package.join("workflow/payload")).unwrap(), BEFORE);
        assert_eq!(fs::metadata(package).unwrap().ino(), f.package_inode);
        let old_record = registry.join("prior-record");
        assert_eq!(fs::read(&old_record).unwrap(), ORIGINAL_RECORD);
        assert_eq!(fs::metadata(old_record).unwrap().ino(), f.record_inode);
        assert_eq!(fs::read_dir(registry.join("registry")).unwrap().count(), 1);
        let retained_stage = fs::read_dir(registry.join("packages"))
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| {
                path.file_name()
                    .unwrap()
                    .to_str()
                    .unwrap()
                    .starts_with(".noko-publish-stage-")
            })
            .unwrap();
        assert_eq!(
            fs::read(retained_stage.join("workflow/payload")).unwrap(),
            AFTER
        );
    }
}

#[tokio::test]
async fn changed_records_parent_retains_package_evidence_and_reports_failed_restore() {
    let f = Fixture::new();
    let error = f.collide(FaultPoint::AfterTempWrite, true).await;
    assert!(matches!(
        error,
        PublishError::RecordPackageRollbackFailed { .. }
    ));
    let registry = &f.request.registry_root;
    let package = registry.join("packages/fixture");
    assert_eq!(fs::read(package.join("workflow/payload")).unwrap(), AFTER);
    let original = fs::read_dir(registry.join("packages"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with(".noko-publish-backup-")
        })
        .unwrap();
    assert_eq!(fs::metadata(&original).unwrap().ino(), f.package_inode);
    assert_eq!(fs::read(original.join("workflow/payload")).unwrap(), BEFORE);
    let prior_record = registry.join("prior-records/fixture.json");
    assert_eq!(fs::read(&prior_record).unwrap(), ORIGINAL_RECORD);
    assert_eq!(fs::metadata(prior_record).unwrap().ino(), f.record_inode);
}

struct ProjectionCollision {
    registry: PathBuf,
    admitted_absence: PathBuf,
    independent: PathBuf,
    fired: AtomicBool,
}

impl FaultHooks for ProjectionCollision {
    fn at(&self, point: FaultPoint, relative: &str) -> Result<(), FsafeError> {
        if point == FaultPoint::AfterTempWrite
            && relative.starts_with(".noko-publish-file-stage-")
            && !self.fired.swap(true, Ordering::SeqCst)
        {
            assert_eq!(
                fs::read(self.registry.join("packages/fixture/workflow/payload")).unwrap(),
                AFTER
            );
            assert_eq!(
                fs::read(self.registry.join("registry/fixture.json")).unwrap(),
                ORIGINAL_RECORD
            );
            assert_eq!(
                fs::read(self.registry.join(INDEX_NAME)).unwrap(),
                ORIGINAL_INDEX
            );
            assert!(!self.admitted_absence.exists());
            fs::rename(&self.independent, &self.admitted_absence).unwrap();
        }
        Ok(())
    }
}

#[tokio::test]
async fn late_projection_conflict_restores_independent_registry_outputs() {
    let f = Fixture::new();
    let staging = f.request.working_directory.join(".noko");
    let directories = [
        "",
        "package-cache",
        "package-locks",
        "package-native-addons",
        "package-registry",
        "skills",
        "skills/fixture",
    ]
    .map(|leaf| {
        let path = staging.join(leaf);
        fs::create_dir_all(&path).unwrap();
        let inode = fs::metadata(&path).unwrap().ino();
        (path, inode)
    });
    let first = staging.join("package-cache/fixture.json");
    fs::write(&first, b"admitted cache bytes").unwrap();
    let mode = fs::metadata(&first).unwrap().permissions().mode();
    let foreign = staging.join("package-locks/fixture.json");
    let independent = staging.join("independent-projection");
    fs::write(&independent, b"foreign projection").unwrap();
    let foreign_inode = fs::metadata(&independent).unwrap().ino();
    let registry = &f.request.registry_root;
    let hook = Arc::new(ProjectionCollision {
        registry: registry.clone(),
        admitted_absence: foreign.clone(),
        independent,
        fired: AtomicBool::new(false),
    });
    let pinned = PinnedRoot::open_from_slash(registry, false, Some(hook.clone())).unwrap();
    let read_only = PreflightOnly::default();
    let error = publish_with_registry(
        &f.request,
        &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
        &read_only,
        &f.environment,
        &read_only,
        Some(pinned),
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(
        matches!(error, PublishError::Filesystem(FsafeError::IdentityChanged)),
        "{error:?}"
    );
    assert!(hook.fired.load(Ordering::SeqCst));
    assert_eq!(
        *read_only.commands.lock().unwrap(),
        ["rev-parse", "remote", "remote", "status"]
    );
    assert_eq!(fs::metadata(&foreign).unwrap().ino(), foreign_inode);
    assert_eq!(fs::read(foreign).unwrap(), b"foreign projection");
    assert_eq!(fs::read(&first).unwrap(), b"admitted cache bytes");
    assert_eq!(fs::metadata(first).unwrap().permissions().mode(), mode);
    for (dir, inode) in directories {
        let current = fs::symlink_metadata(dir).unwrap();
        assert!(current.is_dir());
        assert_eq!(current.ino(), inode);
    }
    let package = registry.join("packages/fixture");
    let visible = fs::symlink_metadata(&package).unwrap();
    assert!(visible.is_dir());
    assert_eq!(visible.ino(), f.package_inode);
    assert_eq!(fs::read(package.join("workflow/payload")).unwrap(), BEFORE);
    assert_eq!(
        fs::read(registry.join("registry/fixture.json")).unwrap(),
        ORIGINAL_RECORD
    );
    assert_eq!(fs::read(registry.join(INDEX_NAME)).unwrap(), ORIGINAL_INDEX);
}

#[test]
fn empty_directory_cleanup_preserves_preexisting_children_and_observed_replacement() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let root = Root::open(&base, true, None).unwrap();
    let created = CreatedDirectory::create(&root, "created", 0o700).unwrap();
    let child = base.join("created/child");
    fs::write(&child, INDEPENDENT_CHILD).unwrap();
    created.remove_if_empty(&root).unwrap();
    assert_eq!(fs::read(&child).unwrap(), INDEPENDENT_CHILD);

    let owned = CreatedDirectory::create(&root, "empty", 0o700).unwrap();
    fs::rename(base.join("empty"), base.join("retained")).unwrap();
    fs::create_dir(base.join("empty")).unwrap();
    let replacement = root.stat_at("empty").unwrap().info.identity;
    assert!(matches!(
        owned.remove_if_empty(&root),
        Err(PublishError::Filesystem(FsafeError::IdentityChanged))
    ));
    assert_eq!(root.stat_at("empty").unwrap().info.identity, replacement);
    assert_eq!(
        root.stat_at("retained").unwrap().info.identity,
        owned.identity
    );

    let empty = CreatedDirectory::create(&root, "unused", 0o700).unwrap();
    empty.remove_if_empty(&root).unwrap();
    assert!(stat_optional(&root, "unused").unwrap().is_none());
}

#[test]
fn empty_directory_cleanup_refuses_rebound_parent_even_with_expected_leaf() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let root = Root::open(&base, true, None).unwrap();
    root.mkdir_at("parent", 0o700).unwrap();
    let owned = CreatedDirectory::create(&root, "parent/empty", 0o700).unwrap();
    fs::rename(base.join("parent"), base.join("old-parent")).unwrap();
    fs::create_dir(base.join("parent")).unwrap();
    fs::rename(base.join("old-parent/empty"), base.join("parent/empty")).unwrap();

    assert!(matches!(
        owned.remove_if_empty(&root),
        Err(PublishError::Filesystem(FsafeError::IdentityChanged))
    ));
    assert_eq!(
        root.stat_at("parent/empty").unwrap().info.identity,
        owned.identity
    );
}

#[test]
fn projection_failure_reclaims_only_its_created_empty_directories() {
    let base = tempfile::tempdir().unwrap();
    let base = base.path().canonicalize().unwrap();
    let root = Root::open(&base, true, None).unwrap();
    root.mkdir_at("existing", 0o700).unwrap();
    root.write_atomic("existing/independent.txt", INDEPENDENT_CHILD, 0o600)
        .unwrap();
    let files = std::collections::BTreeMap::from([
        ("created/nested/projection.json".to_owned(), Vec::new()),
        ("existing/projection.json".to_owned(), Vec::new()),
    ]);
    // A missing preimage makes publication fail after preparing every parent,
    // before the first file can be written.
    let result = crate::publish::projections::write(&root, &files, &[], false);
    assert!(matches!(
        result,
        Err(crate::publish::projections::WriteFailure::Restored(
            PublishError::Filesystem(FsafeError::IdentityChanged)
        ))
    ));
    assert!(stat_optional(&root, "created").unwrap().is_none());
    assert_eq!(
        root.read_file("existing/independent.txt", 1024).unwrap(),
        INDEPENDENT_CHILD
    );
}
