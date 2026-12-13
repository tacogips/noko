//! Real process kills (SIGKILL) in the middle of a fanout wave.
use super::*;
use noko_sqlitex::turso::params;
use std::{
    process::{Child, Command},
    time::Duration,
};

mod call_free;
mod local;

const WORKFLOW: &str = "xwf-branch-join";
const TEST: &str = "composition::execution::tests::cross_workflow::kill::\
                    resume_after_a_process_kill_inside_a_branch_call";
/// Present only in the working directory of the process that is to be killed.
const CHILD: &str = ".xwf-kill-child";
const MARKER: &str = ".xwf-kill-ready";

/// Three branches, one at a time.
fn split() -> BTreeMap<&'static str, Value> {
    [("split", json!({"items": [{}, {}, {}]}))].into()
}

fn script(hanging: Option<(&'static str, PathBuf)>) -> Arc<Script> {
    Arc::new(Script {
        replies: split(),
        hanging,
        // The first branch completes; the second one is interrupted.
        returns_before_hanging: 1,
        ..Default::default()
    })
}

/// The host the parent prepared, reopened in the process to be killed.
fn prepared_host(root: PathBuf) -> Host {
    let temp = tempfile::tempdir_in(&root).unwrap();
    let ctx = Composition::from_parts(
        Default::default(),
        [(
            "XDG_CONFIG_HOME".into(),
            root.join("xdg").to_string_lossy().into_owned(),
        )]
        .into(),
        root.join("home"),
        root.join("work"),
        root.join("app"),
        root.join("noko"),
    );
    Host {
        _temp: temp,
        root,
        ctx,
    }
}

/// Launch in the prepared host and never return.
async fn launch_until_killed(root: PathBuf, name: &str, script: Arc<Script>) {
    let host = prepared_host(root);
    let execution = host.execution(name, &script).await;
    let result = launch(&execution, name).await;
    panic!(
        "the launch must be killed while it waits: {:?}",
        result.map_err(|e| e.message)
    );
}

struct Killed(Child);
impl Drop for Killed {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Run `test` again in a separate process, rooted in the prepared host.
fn spawn(host: &Host, test: &str) -> Killed {
    std::fs::write(host.root.join(CHILD), "").unwrap();
    Killed(
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", test, "--nocapture"])
            .current_dir(&host.root)
            .spawn()
            .unwrap(),
    )
}

/// Wait for `ready`, then SIGKILL the process and reap it.
async fn kill_when(host: &Host, mut child: Killed, mut ready: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(120), async {
        while !ready() {
            assert!(child.0.try_wait().unwrap().is_none(), "launch exited early");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the process must reach the kill point");
    child.0.kill().unwrap();
    let status = child.0.wait().unwrap();
    assert_eq!(
        std::os::unix::process::ExitStatusExt::signal(&status),
        Some(9)
    );
    std::fs::remove_file(host.root.join(CHILD)).unwrap();
}

fn child_root() -> Option<PathBuf> {
    let cwd = std::env::current_dir().unwrap();
    cwd.join(CHILD).is_file().then_some(cwd)
}

/// Every session below `root`, in branch order of admission.
fn children(execution: &LocalExecution, root: &SessionId) -> Vec<SessionSnapshot> {
    let ids: Vec<String> = execution
        .store
        .store
        .immediate_transaction(|tx| {
            let mut statement = tx
                .connection()
                .prepare(
                    "SELECT session_id FROM workflow_runtime_snapshots \
                     WHERE parent_session_id=?1 ORDER BY rowid",
                )
                .map_err(|error| StoreError::Backend(error.to_string()))?;
            statement
                .query_map(params![root.as_str()], |row| row.get(0))
                .and_then(Iterator::collect)
                .map_err(|error| StoreError::Backend(error.to_string()))
        })
        .unwrap();
    ids.into_iter()
        .map(|id| load(execution, &SessionId::new(id).unwrap()))
        .collect()
}

#[tokio::test]
async fn resume_after_a_process_kill_inside_a_branch_call() {
    let marker_in = |root: &Path| root.join(MARKER);
    if let Some(root) = child_root() {
        let script = script(Some(("finish", marker_in(&root))));
        return launch_until_killed(root, WORKFLOW, script).await;
    }
    let host = Host::new();
    let marker = marker_in(&host.root);
    kill_when(&host, spawn(&host, TEST), || marker.is_file()).await;

    let resumed = script(None);
    let execution = host.execution(WORKFLOW, &resumed).await;
    let callee = SessionId::new(std::fs::read_to_string(&marker).unwrap()).unwrap();
    let before = load(&execution, &callee);
    assert_eq!(before.status, SessionStatus::Running);
    let root = before.root_session_id.clone();
    assert_ne!(root, callee);
    assert_eq!(load(&execution, &root).status, SessionStatus::Running);
    let branches = children(&execution, &root);
    assert_eq!(branches.len(), 3, "the whole wave was admitted");
    assert_eq!(branches[0].status, SessionStatus::Completed);
    assert_eq!(branches[1].status, SessionStatus::Running);
    assert!(branches[2].executions.is_empty(), "the sibling is queued");

    resume_refused(&execution, WORKFLOW, &root).await;
    // Neither the interrupted effect nor any completed step ran again, and the
    // queued sibling never ran.
    assert!(resumed.steps().is_empty(), "{:?}", resumed.steps());
    let settled = children(&execution, &root);
    assert_eq!(settled.len(), 3);
    assert_eq!(settled[0], branches[0], "the completed branch is untouched");
    assert_eq!(settled[1].status, SessionStatus::Failed);
    // As in Riela, fail-fast stops the wave before the queued sibling starts.
    assert_eq!(settled[2].status, SessionStatus::Cancelled);
    assert!(settled[2].executions.is_empty());
}
