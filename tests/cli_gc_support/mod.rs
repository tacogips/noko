//! Isolated stores, artifact directories, and invocations for ownership tests.
#![allow(dead_code)]
use chrono::{TimeZone, Utc};
use noko_session::{SessionId, SessionSnapshot, SessionStatus};
use noko_store_sqlite::SqliteStore;
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};

pub const MARKER: &str = ".noko-artifact-owner.json";

/// A temporary HOME with a project directory and the application directory.
pub struct Workspace {
    _temp: tempfile::TempDir,
    pub home: PathBuf,
    pub project: PathBuf,
    pub app: PathBuf,
}

impl Workspace {
    pub fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let project = home.join("project");
        let app = home.join(".noko/nokoapp");
        private_dir(&project);
        private_dir(&home.join(".noko"));
        private_dir(&app);
        Self {
            _temp: temp,
            home,
            project,
            app,
        }
    }

    pub fn noko(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &self.home)
            .current_dir(&self.project)
            .args(args)
            .output()
            .unwrap()
    }

    /// Run a command that must succeed and return its JSON report.
    pub fn ok(&self, args: &[&str]) -> Value {
        let output = self.noko(args);
        assert!(
            output.status.success(),
            "{args:?}: {}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    }
}

pub fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

/// A session store holding sessions that ended long ago.
pub fn store(dir: &Path, sessions: &[(&str, SessionStatus)]) {
    private_dir(dir);
    let database = noko_store_sqlite::schema::open(dir).unwrap();
    let store = SqliteStore::from_database(database);
    let time = Utc.timestamp_opt(1, 0).unwrap();
    for (id, status) in sessions {
        let snapshot = SessionSnapshot {
            session_id: SessionId::new(*id).unwrap(),
            root_session_id: SessionId::new(*id).unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("fixture").unwrap(),
            status: *status,
            failure_kind: None,
            current_step_id: None,
            created_at: time,
            updated_at: time,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .create_owned_snapshot(&snapshot, noko_workflow::LOCAL_OWNER, "fixture")
            .unwrap();
    }
}

pub fn sessions(dir: &Path) -> i64 {
    let db = noko_sqlitex::turso::Database::open(
        &dir.join("runtime-message-log.sqlite"),
        noko_sqlitex::turso::OpenMode::StrictReadOnly,
        &noko_sqlitex::turso::SqliteOptions::read_only_default(),
        tokio_util::sync::CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .query_row("SELECT count(*) FROM workflow_runtime_snapshots", (), |r| {
            r.get(0)
        })
        .unwrap()
}

/// A session artifact directory with one file; returns the file.
pub fn artifact(root: &Path, session_id: &str) -> PathBuf {
    private_dir(root);
    let directory = root.join(session_id);
    private_dir(&directory);
    let file = directory.join("result");
    std::fs::write(&file, b"keep").unwrap();
    file
}

/// Write the ownership marker naming `owner` into an artifact directory.
pub fn mark(file: &Path, session_id: &str, owner: &Path) {
    let marker = json!({"version": 1, "sessionId": session_id, "sessionStore": owner});
    std::fs::write(
        file.parent().unwrap().join(MARKER),
        serde_json::to_vec(&marker).unwrap(),
    )
    .unwrap();
}

/// The expected `skippedArtifacts` value for one kept directory.
pub fn skipped(file: &Path, session_id: &str, reason: &str) -> Value {
    json!([{
        "sessionId": session_id,
        "path": file.parent().unwrap().to_str().unwrap(),
        "reason": reason,
    }])
}
