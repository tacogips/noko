use noko_release_units::{
    manifest::parse_manifest,
    pxdocs::{doc_bijection, extract_commands, leak_scan},
};
use std::{collections::BTreeSet, fs, path::Path, process::Command};
use tempfile::tempdir;

#[test]
fn extracts_quoted_arguments_and_rejects_pipes() {
    let binaries = BTreeSet::from(["noko".to_owned()]);
    let input = "````text\n```sh\nnoko ignored\n```\n````\n```sh\nnoko run 'hello world' \"two words\"\n'noko' run \"a\\q\"\nnoko|other\nnoko>file\nnoko run | other\n```\n";
    let (commands, errors) = extract_commands(input, Path::new("test.md"), &binaries);
    assert_eq!(
        commands[0].argv,
        ["noko", "run", "hello world", "two words"]
    );
    assert_eq!(commands[0].line, 7);
    assert_eq!(commands[1].argv, ["noko", "run", "a\\q"]);
    assert_eq!(
        errors.iter().map(|error| error.line).collect::<Vec<_>>(),
        [9, 10, 11]
    );
}

#[test]
fn detects_missing_and_extra_pages() {
    let dir = tempdir().unwrap();
    let docs = dir.path().join("docs");
    fs::create_dir_all(docs.join("commands")).unwrap();
    for file in [
        docs.join("README.md"),
        docs.join("ai-agents.md"),
        dir.path().join("CONTRIBUTING.md"),
        docs.join("commands/extra.md"),
    ] {
        fs::write(file, "").unwrap();
    }
    let manifest = parse_manifest(
        r#"[[units]]
name = "noko"
kind = "formula"
standalone_only = true
binaries = ["noko"]
formulas = []
targets = []
version_command = "--version"
description = "test"
"#,
    )
    .unwrap();
    let errors = doc_bijection(&manifest.units, &docs).unwrap_err();
    assert_eq!(errors.len(), 2);
    assert!(errors.iter().any(|e| e.file.ends_with("noko.md")));
    assert!(errors.iter().any(|e| e.file.ends_with("extra.md")));
}

#[test]
fn finds_case_insensitive_whole_words() {
    assert_eq!(
        leak_scan("Gateway\nkaiba and MONJA\ngateways kaibab _gateway_"),
        [1, 2]
    );
}

#[cfg(unix)]
#[test]
fn gate_detects_stale_command() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempdir().unwrap();
    let root = dir.path();
    for path in ["docs/commands", "packaging/homebrew", "bin", "home"] {
        fs::create_dir_all(root.join(path)).unwrap();
    }
    fs::write(
        root.join("packaging/homebrew/units.toml"),
        r#"[[units]]
name = "noko"
kind = "formula"
standalone_only = true
binaries = ["noko"]
formulas = []
targets = []
version_command = "--version"
description = "test"
"#,
    )
    .unwrap();
    for path in ["docs/README.md", "docs/ai-agents.md", "CONTRIBUTING.md"] {
        fs::write(root.join(path), "").unwrap();
    }
    fs::write(
        root.join("docs/commands/noko.md"),
        "```sh\nnoko stale\n```\n",
    )
    .unwrap();
    let stub = root.join("bin/noko");
    fs::write(
        &stub,
        "#!/bin/sh\nif [ \"$1\" = valid ] && [ \"$2\" = --help ]; then exit 0; fi\nexit 2\n",
    )
    .unwrap();
    fs::set_permissions(&stub, fs::Permissions::from_mode(0o755)).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-px-docs"))
        .args([
            "--root",
            root.to_str().unwrap(),
            "--bin-dir",
            root.join("bin").to_str().unwrap(),
            "--home",
            root.join("home").to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("noko.md:2:"));
    fs::write(
        root.join("docs/commands/noko.md"),
        "```sh\nnoko valid\n```\n",
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-px-docs"))
        .args([
            "--root",
            root.to_str().unwrap(),
            "--bin-dir",
            root.join("bin").to_str().unwrap(),
            "--home",
            root.join("home").to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
