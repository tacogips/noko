mod test_db;
use noko_clock::FakeClock;
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_retention::gc_collector::{Collector, GCScope};
use noko_sqlitex::turso::params;
use std::{future::Future, pin::Pin, sync::Arc};
use test_db::TestDb;
use tokio_util::sync::CancellationToken;

struct NoGit;
impl ProcessRunner for NoGit {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        panic!("user scope must not run git")
    }
}

#[cfg(unix)]
#[tokio::test]
async fn symlinked_scope_ancestor_does_not_delete_outside_store() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let real = base.join("real");
    std::fs::create_dir_all(real.join(".noko/workflow-history/w/snapshots/old")).unwrap();
    let alias = base.join("alias");
    symlink(&real, &alias).unwrap();
    let collector = Collector {
        home: alias,
        project: real.clone(),
        git: "/usr/bin/git".into(),
        scope: GCScope::User,
        cutoff_ns: i128::MAX,
        runner: Arc::new(NoGit),
        clock: Arc::new(FakeClock::new(
            chrono::DateTime::from_timestamp(1_700_000_000, 0).unwrap(),
        )),
    };
    let report = collector.collect(CancellationToken::new()).await;
    assert!(report.removed.is_empty());
    assert!(!report.skipped.is_empty());
    assert!(real.join(".noko/workflow-history/w/snapshots/old").exists());
}

#[tokio::test]
async fn user_scope_protects_live_task_and_ignores_legacy_store() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    for (store, state) in [(".noko", "running"), (".riela", "succeeded")] {
        let root = home.join(store);
        std::fs::create_dir_all(root.join("sessions/handovers/live")).unwrap();
        std::fs::create_dir_all(root.join("sessions/handovers/orphan")).unwrap();
        std::fs::create_dir_all(root.join("sessions/payloads")).unwrap();
        let db = TestDb::open(root.join("runtime-message-log.sqlite")).unwrap();
        db.execute_batch("CREATE TABLE work_tasks(id TEXT PRIMARY KEY,state TEXT NOT NULL)")
            .unwrap();
        db.execute("INSERT INTO work_tasks VALUES ('live',?1)", params![state])
            .unwrap();
    }
    let collector = Collector {
        home: home.clone(),
        project: home.clone(),
        git: "/usr/bin/git".into(),
        scope: GCScope::User,
        cutoff_ns: i128::MAX,
        runner: Arc::new(NoGit),
        clock: Arc::new(FakeClock::new(
            chrono::DateTime::from_timestamp(1_700_000_000, 0).unwrap(),
        )),
    };
    let report = collector.collect(CancellationToken::new()).await;
    assert_eq!(report.removed_session_count, 0);
    let store = home.join(".noko");
    assert!(store.join("sessions/handovers/live").exists());
    assert!(!store.join("sessions/handovers/orphan").exists());
    assert!(store.join("sessions/payloads").exists());
    let legacy = home.join(".riela");
    assert!(legacy.join("sessions/handovers/live").exists());
    assert!(legacy.join("sessions/handovers/orphan").exists());
    assert!(legacy.join("sessions/payloads").exists());
    assert!(
        report
            .removed
            .iter()
            .chain(&report.skipped)
            .all(|entry| !entry.contains(".riela"))
    );
}

#[tokio::test]
async fn project_scope_handles_real_git_refs_and_corrupt_task_database() {
    use std::io::Write;
    use std::process::{Command, Stdio};
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().canonicalize().unwrap();
    let git = std::path::Path::new("/usr/bin/git");
    let run = |args: &[&str]| {
        let output = Command::new(git)
            .current_dir(&project)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap().trim().to_owned()
    };
    run(&["init", "-q"]);
    let mut child = Command::new(git)
        .current_dir(&project)
        .args(["hash-object", "-w", "--stdin"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"handover").unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success());
    let object = String::from_utf8(out.stdout).unwrap().trim().to_owned();
    run(&["update-ref", "refs/noko/handovers/live/h", &object]);
    run(&["update-ref", "refs/noko/handovers/orphan/h", &object]);
    run(&["update-ref", "refs/riela/handovers/orphan/h", &object]);
    let store = project.join(".noko");
    std::fs::create_dir_all(store.join("sessions/handovers/orphan")).unwrap();
    let db = store.join("runtime-message-log.sqlite");
    std::fs::write(&db, b"corrupt").unwrap();
    let collector = Collector {
        home: project.clone(),
        project: project.clone(),
        git: git.into(),
        scope: GCScope::Project,
        cutoff_ns: i128::MAX,
        runner: Arc::new(noko_procrun::SystemProcessRunner),
        clock: Arc::new(noko_clock::SystemClock),
    };
    let report = collector.collect(CancellationToken::new()).await;
    assert!(report.removed.is_empty());
    assert!(store.join("sessions/handovers/orphan").exists());
    assert!(
        !run(&[
            "for-each-ref",
            "--format=%(refname)",
            "refs/noko/handovers/orphan/"
        ])
        .is_empty()
    );
    std::fs::remove_file(&db).unwrap();
    let conn = TestDb::open(&db).unwrap();
    conn.execute_batch("CREATE TABLE work_tasks(id TEXT PRIMARY KEY,state TEXT NOT NULL); INSERT INTO work_tasks VALUES('live','running');").unwrap();
    drop(conn);
    let report = collector.collect(CancellationToken::new()).await;
    assert!(
        report
            .removed
            .iter()
            .any(|r| r == "refs/noko/handovers/orphan/h")
    );
    assert!(
        report
            .removed
            .iter()
            .chain(&report.skipped)
            .all(|entry| !entry.starts_with("refs/riela/"))
    );
    assert!(!store.join("sessions/handovers/orphan").exists());
    assert_eq!(
        run(&[
            "for-each-ref",
            "--format=%(refname)",
            "refs/riela/handovers/"
        ]),
        "refs/riela/handovers/orphan/h"
    );
    assert_eq!(
        run(&[
            "for-each-ref",
            "--format=%(refname)",
            "refs/noko/handovers/"
        ]),
        "refs/noko/handovers/live/h"
    );
}
