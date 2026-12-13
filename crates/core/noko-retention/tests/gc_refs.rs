mod test_db;
use noko_clock::FakeClock;
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_retention::gc_refs::collect_refs;
use std::{future::Future, pin::Pin, sync::Mutex};
use test_db::TestDb;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct FakeRunner(Mutex<Vec<Vec<String>>>);
impl ProcessRunner for FakeRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            assert!(!spec.inherit_env);
            assert!(spec.deadline.is_some());
            self.0.lock().unwrap().push(spec.args.clone());
            let stdout = if spec.args[0] == "for-each-ref" {
                format!(
                    "refs/noko/handovers/live/h\0{}\nrefs/noko/handovers/orphan/h\0{}\n",
                    "a".repeat(40),
                    "b".repeat(40)
                )
                .into_bytes()
            } else {
                Vec::new()
            };
            Ok(RunResult {
                stdout,
                ..RunResult::default()
            })
        })
    }
}

#[tokio::test]
async fn refs_use_all_task_databases_and_expected_object_ids() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let db = root.join("tasks.sqlite");
    let conn = TestDb::open(&db).unwrap();
    conn.execute_batch("CREATE TABLE work_tasks(id TEXT PRIMARY KEY,state TEXT NOT NULL); INSERT INTO work_tasks VALUES('live','running');").unwrap();
    drop(conn);
    let runner = FakeRunner::default();
    let clock = FakeClock::new(chrono::DateTime::from_timestamp(1_700_000_000, 0).unwrap());
    let result = collect_refs(
        &root,
        std::path::Path::new("/usr/bin/git"),
        &[db],
        &runner,
        &clock,
        CancellationToken::new(),
    )
    .await;
    assert_eq!(result.removed, ["refs/noko/handovers/orphan/h"]);
    assert_eq!(result.skipped, ["refs/noko/handovers/live/h"]);
    let calls = runner.0.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert_eq!(
        calls[0],
        [
            "for-each-ref",
            "--format=%(refname)%00%(objectname)",
            "refs/noko/handovers/"
        ]
    );
    assert_eq!(
        calls[1],
        [
            "update-ref",
            "-d",
            "refs/noko/handovers/orphan/h",
            &"b".repeat(40)
        ]
    );
}
