use noko_plugin_pdf_core::synth;
use std::process::Command;

#[test]
fn full_operations_preserve_input() {
    let dir = tempfile::tempdir().unwrap();
    let input = synth::simple(2, "hello");
    std::fs::write(dir.path().join("sample.pdf"), &input).unwrap();
    std::fs::write(dir.path().join("password"), "secret").unwrap();
    std::fs::create_dir(dir.path().join("parts")).unwrap();
    let mut split_outputs = Vec::new();
    for args in [
        &["--help"][..],
        &["--version"],
        &["info", "sample.pdf"],
        &["text", "sample.pdf"],
        &[
            "merge",
            "sample.pdf",
            "sample.pdf",
            "--output",
            "merged.pdf",
        ],
        &[
            "split",
            "sample.pdf",
            "--each-page",
            "--output-dir",
            "parts",
        ],
        &[
            "encrypt",
            "--algorithm",
            "aes-256",
            "--user-password-file",
            "password",
            "sample.pdf",
            "--output",
            "encrypted.pdf",
        ],
        &[
            "decrypt",
            "--password-file",
            "password",
            "encrypted.pdf",
            "--output",
            "decrypted.pdf",
        ],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-pdf"))
            .current_dir(dir.path())
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        if args[0] == "split" {
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            split_outputs = value["outputs"]
                .as_array()
                .unwrap()
                .iter()
                .map(|path| path.as_str().unwrap().to_owned())
                .collect();
        }
        assert_eq!(std::fs::read(dir.path().join("sample.pdf")).unwrap(), input);
    }

    for (file, pages) in [("merged.pdf", 4), ("decrypted.pdf", 2)] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-pdf"))
            .current_dir(dir.path())
            .args(["info", file])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{file}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["result"]["pageCount"], pages, "{file}");
    }
    let parts: Vec<_> = std::fs::read_dir(dir.path().join("parts"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    assert_eq!(parts.len(), 2);
    assert!(parts.iter().all(|path| path.is_file()));
    let mut actual: Vec<_> = parts
        .iter()
        .map(|path| {
            path.strip_prefix(dir.path())
                .unwrap()
                .to_str()
                .unwrap()
                .to_owned()
        })
        .collect();
    actual.sort();
    split_outputs.sort();
    assert_eq!(split_outputs, actual);

    let encrypted = Command::new(env!("CARGO_BIN_EXE_noko-pdf"))
        .current_dir(dir.path())
        .args(["info", "encrypted.pdf"])
        .output()
        .unwrap();
    assert_eq!(encrypted.status.code(), Some(6));
    let error: serde_json::Value = serde_json::from_slice(&encrypted.stderr).unwrap();
    assert_eq!(error["error"]["kind"], "passwordRequired");
}

#[test]
fn version_identifies_rust_runtime() {
    let output = Command::new(env!("CARGO_BIN_EXE_noko-pdf"))
        .args(["--version", "--pretty"])
        .output()
        .unwrap();
    assert!(output.status.success());
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["runtime"], "rust");
    assert_eq!(value["name"], "noko-pdf");
}

#[test]
fn workflow_redaction_failure_exits_without_output() {
    use std::io::Write;
    use std::process::Stdio;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("sample.pdf"), synth::simple(1, "hello")).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko-pdf"))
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
