use noko_plugin_pdf_cli::{Context, Role, SupervisorMode, dispatch};
use noko_plugin_pdf_core::synth;
#[test]
fn plugin_paths_cannot_escape() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "test")).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: true,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    for path in ["../a.pdf", "/tmp/a.pdf"] {
        let r = dispatch(Role::Reader, &["info".into(), path.into()], &ctx, None);
        let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
        assert_eq!(v["error"]["kind"], "pathEscape");
    }
}
#[cfg(unix)]
#[test]
fn symlinked_output_and_in_place_are_denied() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("a.pdf"),
        synth::with_attachment("../escape.txt", b"payload"),
    )
    .unwrap();
    symlink(outside.path(), dir.path().join("link")).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: true,
        stdin: vec![],
        worker_executable: None,
        supervisor: SupervisorMode::InProcess,
    };
    let r = dispatch(
        Role::Reader,
        &[
            "extract-attachments".into(),
            "a.pdf".into(),
            "--output-dir".into(),
            "link".into(),
        ],
        &ctx,
        None,
    );
    let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
    assert_eq!(v["error"]["kind"], "pathEscape");
    assert!(!outside.path().join("escape.txt").exists());
    let r = dispatch(
        Role::Full,
        &[
            "rotate".into(),
            "a.pdf".into(),
            "--pages".into(),
            "1".into(),
            "--degrees".into(),
            "90".into(),
            "--in-place".into(),
        ],
        &ctx,
        None,
    );
    let v: serde_json::Value = serde_json::from_str(&r.output).unwrap();
    assert_eq!(v["error"]["kind"], "policyDenied");
}

#[cfg(unix)]
#[test]
fn child_worker_timeout_abort_and_malformed_output_are_contained() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "test")).unwrap();
    let worker = dir.path().join("worker.sh");
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: Some(worker.clone()),
        supervisor: SupervisorMode::ChildProcess,
    };
    for (script, expected, code) in [
        ("#!/bin/sh\nexec /bin/sleep 2\n", "timeout", 5),
        ("#!/bin/sh\nkill -ABRT $$\n", "libraryPanic", 8),
        ("#!/bin/sh\nprintf 'invalid'\n", "workerFailed", 8),
    ] {
        std::fs::write(&worker, script).unwrap();
        std::fs::set_permissions(&worker, std::fs::Permissions::from_mode(0o700)).unwrap();
        let start = std::time::Instant::now();
        let response = dispatch(
            Role::Reader,
            &[
                "info".into(),
                "a.pdf".into(),
                "--timeout-ms".into(),
                if expected == "timeout" {
                    "150"
                } else {
                    "30000"
                }
                .into(),
            ],
            &ctx,
            None,
        );
        let value: serde_json::Value = serde_json::from_str(&response.output).unwrap();
        assert_eq!(response.exit_code, code, "{}", response.output);
        assert_eq!(value["error"]["kind"], expected);
        assert!(start.elapsed() < std::time::Duration::from_secs(35));
    }
}

#[cfg(unix)]
#[test]
fn child_worker_accepts_base64_output_near_decoded_limit() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "test")).unwrap();
    std::fs::create_dir(dir.path().join("out")).unwrap();
    let decoded_len = 4 * 1024 * 1024 - 1;
    let encoded = "AAAA".repeat(decoded_len / 3);
    let response = serde_json::json!({"ok": true, "result": {}, "files": [{"name": "payload.bin", "base64": encoded}]});
    let response_path = dir.path().join("response.json");
    std::fs::write(&response_path, serde_json::to_vec(&response).unwrap()).unwrap();
    let worker = dir.path().join("worker.sh");
    std::fs::write(
        &worker,
        format!(
            "#!/bin/sh\n/bin/cat >/dev/null\n/bin/cat '{}'\n",
            response_path.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&worker, std::fs::Permissions::from_mode(0o700)).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: Some(worker),
        supervisor: SupervisorMode::ChildProcess,
    };
    let response = dispatch(
        Role::Reader,
        &[
            "extract-attachments".into(),
            "a.pdf".into(),
            "--output-dir".into(),
            "out".into(),
            "--max-output-bytes".into(),
            (4 * 1024 * 1024).to_string(),
            "--timeout-ms".into(),
            "30000".into(),
        ],
        &ctx,
        None,
    );
    assert_eq!(response.exit_code, 0, "{}", response.output);
    assert_eq!(
        std::fs::metadata(dir.path().join("out/payload.bin"))
            .unwrap()
            .len(),
        decoded_len as u64
    );
}

#[cfg(unix)]
fn wait_for_worker_pid(path: &std::path::Path) -> Option<String> {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while std::time::Instant::now() < deadline {
        if let Ok(pid) = std::fs::read_to_string(path)
            && !pid.is_empty()
            && pid.bytes().all(|byte| byte.is_ascii_digit())
        {
            return Some(pid);
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    None
}

#[cfg(unix)]
fn assert_worker_reaped(pid: &str) {
    let status = std::process::Command::new("/bin/kill")
        .arg("-0")
        .arg(pid)
        .stderr(std::process::Stdio::null())
        .status()
        .unwrap();
    assert!(!status.success(), "worker remains alive after supervision");
}

#[cfg(unix)]
#[test]
fn oversized_worker_response_is_killed_before_timeout() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "test")).unwrap();
    let worker = dir.path().join("worker.sh");
    let pid_file = dir.path().join("worker.pid");
    let release_file = dir.path().join("release");
    std::fs::write(
        &worker,
        format!(
            "#!/bin/sh\nprintf '%s' \"$$\" > '{}'\nwhile [ ! -f '{}' ]; do /bin/sleep 0.01; done\n/usr/bin/head -c 1100000 /dev/zero\nexec /bin/sleep 60\n",
            pid_file.display(), release_file.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&worker, std::fs::Permissions::from_mode(0o700)).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: Some(worker),
        supervisor: SupervisorMode::ChildProcess,
    };
    let task = std::thread::spawn(move || {
        dispatch(
            Role::Reader,
            &[
                "info".into(),
                "a.pdf".into(),
                "--max-output-bytes".into(),
                "1".into(),
                "--timeout-ms".into(),
                "30000".into(),
            ],
            &ctx,
            None,
        )
    });
    let pid = wait_for_worker_pid(&pid_file);
    if pid.is_some() {
        std::fs::write(release_file, b"go").unwrap();
    }
    // Join even on readiness failure so supervision reaps its child before the test exits.
    let response = task.join().unwrap();
    let pid = pid.expect("worker did not signal readiness within 10 seconds");
    let value: serde_json::Value = serde_json::from_str(&response.output).unwrap();
    assert_eq!(value["error"]["kind"], "workerFailed");
    assert_eq!(value["error"]["message"], "outputTooLarge");
    assert_worker_reaped(&pid);
}

#[cfg(unix)]
#[test]
fn timed_out_worker_is_reaped() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("a.pdf"), synth::simple(1, "test")).unwrap();
    let worker = dir.path().join("worker.sh");
    let pid_file = dir.path().join("worker.pid");
    std::fs::write(
        &worker,
        format!(
            "#!/bin/sh\nprintf '%s' \"$$\" > '{}'; exec /bin/sleep 60\n",
            pid_file.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&worker, std::fs::Permissions::from_mode(0o700)).unwrap();
    let ctx = Context {
        working_directory: dir.path().to_owned(),
        plugin_mode: false,
        stdin: vec![],
        worker_executable: Some(worker),
        supervisor: SupervisorMode::ChildProcess,
    };
    // The production deadline starts on spawn; allow ample startup time under load.
    let task = std::thread::spawn(move || {
        dispatch(
            Role::Reader,
            &[
                "info".into(),
                "a.pdf".into(),
                "--timeout-ms".into(),
                "15000".into(),
            ],
            &ctx,
            None,
        )
    });
    let pid = wait_for_worker_pid(&pid_file);
    let response = task.join().unwrap();
    let pid = pid.expect("worker did not signal readiness within 10 seconds");
    assert_eq!(response.exit_code, 5);
    assert_worker_reaped(&pid);
}
