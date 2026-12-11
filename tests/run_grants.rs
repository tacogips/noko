//! Integration coverage for composition-root provider grants.
#[path = "support/short_socket.rs"]
mod short_socket;
use noko::composition::grants;

use noko_workflow::model::WorkflowId;

#[cfg(unix)]
#[test]
fn cursor_launcher_rejects_world_writable() {
    use std::os::unix::fs::{PermissionsExt, symlink};

    let root = tempfile::tempdir().unwrap();
    let canonical_root = root.path().canonicalize().unwrap();
    let launcher = canonical_root.join("launcher");
    let link = canonical_root.join("link");
    std::fs::write(&launcher, "fixture").unwrap();
    symlink(&launcher, &link).unwrap();
    let workflow = WorkflowId::new("fixture").unwrap();
    let config = root.path().join("config.toml");
    let write_config = |launcher: &std::path::Path, cwd: &std::path::Path| {
        std::fs::write(
            &config,
            format!(
                "[providers.cursor]\nlauncher = {:?}\ncwd = {:?}\n",
                launcher.to_str().unwrap(),
                cwd.to_str().unwrap()
            ),
        )
        .unwrap();
    };
    assert!(grants::cursor_grant(root.path(), workflow.clone()).is_none());
    std::fs::write(&config, "invalid = [").unwrap();
    assert!(grants::cursor_grant(root.path(), workflow.clone()).is_none());
    for mode in [0o777, 0o720, 0o600] {
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(mode)).unwrap();
        write_config(&launcher, root.path());
        assert!(
            grants::cursor_grant(root.path(), workflow.clone()).is_none(),
            "mode {mode:o}"
        );
    }
    std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
    for (bad_launcher, bad_cwd) in [
        (link.as_path(), root.path()),
        (root.path(), root.path()),
        (std::path::Path::new("relative"), root.path()),
        (launcher.as_path(), std::path::Path::new("relative")),
    ] {
        write_config(bad_launcher, bad_cwd);
        assert!(grants::cursor_grant(root.path(), workflow.clone()).is_none());
    }
    write_config(&launcher, root.path());
    let mut grant = grants::cursor_grant(root.path(), workflow.clone()).unwrap();
    use noko_server::builtin_execution::sdk_worker::SdkWorkerKind;
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Cursor, false)
            .is_some()
    );
    grant.default_model = "not-in-catalog".into();
    assert!(
        grant
            .authorize(&workflow, SdkWorkerKind::Cursor, false)
            .is_none()
    );
}

#[cfg(unix)]
struct CursorWorkflow {
    home: tempfile::TempDir,
    workflow: std::path::PathBuf,
    app_root: std::path::PathBuf,
    marker: std::path::PathBuf,
}

#[cfg(unix)]
impl CursorWorkflow {
    fn new(model: Option<&str>) -> Self {
        use std::os::unix::fs::PermissionsExt;
        let home = short_socket::home();
        let root = home.path().canonicalize().unwrap();
        let workflow = root.join("workflow");
        let app_root = root.join(".noko/nokoapp");
        std::fs::create_dir_all(&workflow).unwrap();
        std::fs::create_dir_all(&app_root).unwrap();
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut config = serde_json::json!({"promptTemplate":"hello"});
        if let Some(model) = model {
            config["model"] = model.into();
        }
        std::fs::write(workflow.join("workflow.json"), serde_json::to_vec(&serde_json::json!({
            "id":"cursor-fixture", "nodes":[{"id":"sdk","kind":"plugin","pluginId":"noko/cursor-sdk-worker","version":"1","config":config}],
            "steps":[{"id":"s","nodeId":"sdk"}]
        })).unwrap()).unwrap();
        let marker = root.join("launched");
        Self {
            home,
            workflow,
            app_root,
            marker,
        }
    }

    fn configure_launcher(&self) {
        use std::os::unix::fs::PermissionsExt;
        let launcher = self.home.path().canonicalize().unwrap().join("launcher");
        let script = format!(
            r##"#!/usr/bin/python3
import json, os, sys
assert sys.argv[1:] == ['acp']
open({marker}, 'w').write('started')
for line in sys.stdin:
    m = json.loads(line)
    method = m.get('method')
    if method == 'initialize': result = {{'protocolVersion': 1}}
    elif method == 'session/new': result = {{'sessionId': 'test', 'models': {{'currentModelId': 'default', 'availableModels': []}}}}
    elif method == 'session/set_model':
        open({model_marker}, 'w').write(m['params']['modelId'])
        raise AssertionError('placeholder must not select a model')
    elif method == 'session/prompt':
        print(json.dumps({{'jsonrpc':'2.0','method':'session/update','params':{{'sessionId':'test','update':{{'sessionUpdate':'agent_message_chunk','content':{{'type':'text','text':'fixture-reply'}}}}}}}}), flush=True)
        result = {{'stopReason':'end_turn'}}
    else: continue
    print(json.dumps({{'jsonrpc':'2.0','id':m['id'],'result':result}}), flush=True)
"##,
            marker = serde_json::to_string(self.marker.to_str().unwrap()).unwrap(),
            model_marker =
                serde_json::to_string(self.home.path().join("model").to_str().unwrap()).unwrap()
        );
        std::fs::write(&launcher, script).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(
            self.app_root.join("config.toml"),
            format!(
                "[providers.cursor]\nlauncher = {:?}\ncwd = {:?}\n",
                launcher.to_str().unwrap(),
                self.home.path().canonicalize().unwrap().to_str().unwrap()
            ),
        )
        .unwrap();
    }

    fn assert_sdk_rejected(&self, result: &std::process::Output) {
        use noko_session::SessionStore;
        assert!(String::from_utf8_lossy(&result.stderr).contains("EXECUTION_FAILED"));
        let database = noko_store_sqlite::schema::open(
            &self.home.path().canonicalize().unwrap().join("sessions"),
        )
        .unwrap();
        let id: String = database
            .connection()
            .query_row(
                "SELECT session_id FROM workflow_runtime_snapshots ORDER BY rowid DESC LIMIT 1",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let id = noko_session::SessionId::new(&id).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(database);
        let snapshot = store.load(&id).unwrap();
        assert!(
            snapshot
                .executions
                .iter()
                .filter_map(|execution| execution.failure_reason.as_deref())
                .any(|reason| reason.contains("invalid or unauthorized SDK worker request")),
            "{:?}",
            snapshot.executions
        );
    }

    fn run(&self) -> std::process::Output {
        std::process::Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", self.home.path().canonicalize().unwrap())
            .arg("run")
            .arg(&self.workflow)
            .arg("--session-store")
            .arg(self.home.path().canonicalize().unwrap().join("sessions"))
            .arg("--output")
            .arg("json")
            .output()
            .unwrap()
    }
}

#[cfg(unix)]
#[test]
fn run_cursor_workflow_without_launcher_fails_closed() {
    let fixture = CursorWorkflow::new(None);
    let result = fixture.run();
    assert!(
        !result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stdout)
    );
    fixture.assert_sdk_rejected(&result);
    assert!(!fixture.marker.exists());
}

#[cfg(unix)]
#[test]
fn run_cursor_workflow_uses_authorized_model() {
    let model = noko_modelcatalog::manifest_models()
        .into_iter()
        .filter(|entry| entry.backend == noko_modelcatalog::ExecutionBackend::CursorAcp)
        .map(|entry| entry.id)
        .min()
        .unwrap();
    let fixture = CursorWorkflow::new(Some(&model));
    fixture.configure_launcher();
    let result = fixture.run();
    assert!(
        result.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr)
    );
    assert!(fixture.marker.exists());
    assert!(!fixture.home.path().join("model").exists());
    let output: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(output["output"]["text"], "fixture-reply");
    assert_eq!(output["output"]["model"], model);
}

#[cfg(unix)]
#[test]
fn run_cursor_workflow_uses_default_model() {
    let model = noko_modelcatalog::manifest_models()
        .into_iter()
        .filter(|entry| entry.backend == noko_modelcatalog::ExecutionBackend::CursorAcp)
        .map(|entry| entry.id)
        .min()
        .unwrap();
    let fixture = CursorWorkflow::new(None);
    fixture.configure_launcher();
    let result = fixture.run();
    assert!(
        result.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&result.stdout),
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(model, "cursor");
    assert!(!fixture.home.path().join("model").exists());
}

#[cfg(unix)]
#[test]
fn run_cursor_workflow_rejects_wrong_model() {
    let fixture = CursorWorkflow::new(Some("unauthorized-model"));
    fixture.configure_launcher();
    let result = fixture.run();
    assert!(!result.status.success());
    fixture.assert_sdk_rejected(&result);
    assert!(!fixture.marker.exists(), "unauthorized model launched ACP");
}
