use noko_plugin_pdf_core::synth;
use std::{
    io::Write,
    process::{Command, Output, Stdio},
};

fn run(dir: &std::path::Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
        .current_dir(dir)
        .args(args)
        .output()
        .unwrap()
}
fn error(output: Output, code: i32, kind: &str) {
    assert_eq!(
        output.status.code(),
        Some(code),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
    assert_eq!(value["error"]["kind"], kind);
}
#[test]
fn reader_commands_and_worker_limits() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("sample.pdf"), synth::simple(2, "hello")).unwrap();
    for args in [
        &["--help"][..],
        &["--version"],
        &["info", "sample.pdf"],
        &["text", "sample.pdf"],
    ] {
        let output = run(dir.path(), args);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    error(run(dir.path(), &["merge", "sample.pdf"]), 3, "tierDenied");
    std::fs::write(dir.path().join("bomb.pdf"), synth::flate_bomb(2 << 20)).unwrap();
    error(
        run(
            dir.path(),
            &["info", "bomb.pdf", "--max-stream-bytes", "1048576"],
        ),
        5,
        "limitExceeded",
    );
    std::fs::write(dir.path().join("cycle.pdf"), synth::pages_cycle()).unwrap();
    error(run(dir.path(), &["info", "cycle.pdf"]), 4, "invalidPdf");
    std::fs::write(dir.path().join("many.pdf"), synth::many_pages(2000)).unwrap();
    error(
        run(dir.path(), &["info", "many.pdf", "--timeout-ms", "1"]),
        5,
        "timeout",
    );
}
#[test]
fn workflow_echoes_step_and_plugin_rejects_absolute_output() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("sample.pdf"),
        synth::with_attachment("x", b"x"),
    )
    .unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
        .current_dir(dir.path())
        .arg("workflow-read")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(br#"{"version":"1","stepId":"step-1","addon":{"inputs":{"operation":"info","path":"sample.pdf"}}}"#).unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success());
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(value["stepId"], "step-1");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
        .current_dir(dir.path())
        .env("NOKO_PLUGIN_ID", "test")
        .args(["extract-attachments", "sample.pdf", "--output-dir"])
        .arg(dir.path())
        .output()
        .unwrap();
    error(output, 3, "pathEscape");
}

#[test]
fn version_identifies_rust_runtime() {
    let dir = tempfile::tempdir().unwrap();
    let plain = run(dir.path(), &["--version"]);
    assert_eq!(
        String::from_utf8(plain.stdout).unwrap().trim(),
        concat!("noko-pdf-reader ", env!("CARGO_PKG_VERSION"))
    );
    let json = run(dir.path(), &["--version", "--pretty"]);
    assert!(json.status.success());
    let value: serde_json::Value = serde_json::from_slice(&json.stdout).unwrap();
    assert_eq!(value["runtime"], "rust");
    assert_eq!(value["name"], "noko-pdf-reader");
}

#[cfg(unix)]
#[test]
fn timed_out_worker_is_reaped_by_reader_binary() {
    use std::os::unix::process::CommandExt;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("many.pdf"), synth::many_pages(2000)).unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
        .current_dir(dir.path())
        .args(["info", "many.pdf", "--timeout-ms", "1"])
        .process_group(0)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let group = child.id();
    error(child.wait_with_output().unwrap(), 5, "timeout");
    let processes = Command::new("ps")
        .args(["-axo", "pgid=,stat="])
        .output()
        .unwrap();
    assert!(processes.status.success());
    let listing = String::from_utf8(processes.stdout).unwrap();
    assert!(
        listing.lines().all(|line| {
            line.split_whitespace()
                .next()
                .and_then(|v| v.parse::<u32>().ok())
                != Some(group)
        }),
        "worker process remains after timeout: {listing}"
    );
}

#[test]
fn workflow_redaction_failure_exits_without_output() {
    use std::io::Write;
    use std::process::Stdio;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("sample.pdf"), synth::simple(1, "hello")).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko-pdf-reader"))
        .current_dir(dir.path())
        .env("HOME", dir.path())
        .env("NOKO_STATE_DIR", dir.path().join("state"))
        .arg("workflow-read")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(
            br#"{"stepId":"REDACTED","addon":{"inputs":{"operation":"info","path":"sample.pdf","password":"REDACTED"}}}"#,
        )
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(output.stderr.is_empty());
}
