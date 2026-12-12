#![forbid(unsafe_code)]

mod common;

#[cfg(unix)]
#[test]
fn plugin_workflow_runs_through_symlinked_binary_directory() {
    use common::config_db::IsolatedNokoEnv;
    use std::{os::unix::fs::symlink, path::Path, process::Command};

    let env = IsolatedNokoEnv::new();
    let temp = tempfile::Builder::new()
        .prefix("nk-can-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let root = temp.path().canonicalize().unwrap();
    let executable = Path::new(env!("CARGO_BIN_EXE_noko"));
    let linked_dir = root.join("bin");
    symlink(executable.parent().unwrap(), &linked_dir).unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/parity/fixtures/impl11-canonical/custom");
    let run = |args: &[&std::ffi::OsStr]| {
        let isolated = env.command();
        let mut command = Command::new(linked_dir.join("noko"));
        for (key, value) in isolated.get_envs() {
            if let Some(value) = value {
                command.env(key, value);
            } else {
                command.env_remove(key);
            }
        }
        command.current_dir(&root).args(args).output().unwrap()
    };
    let plugin = fixture.join("plugin");
    let linked = run(&["plugin".as_ref(), "link".as_ref(), plugin.as_os_str()]);
    assert!(
        linked.status.success(),
        "{}",
        String::from_utf8_lossy(&linked.stderr)
    );

    env.register_workflow_path(&fixture.join("noko/workflow/fixture"));
    let output = run(&[
        "workflow".as_ref(),
        "run".as_ref(),
        "fixture".as_ref(),
        "--output".as_ref(),
        "json".as_ref(),
    ]);
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "completed", "{result}");
    assert_eq!(
        result["output"],
        serde_json::json!({"value": 42}),
        "{result}"
    );
}
