use std::{fs, path::Path, process::Command};

const CUTOVER: &str = include_str!("../design-docs/specs/design-verification-cutover.md");
const COMMAND: &str = include_str!("../design-docs/specs/command.md");
const UNITS: &str = include_str!("../packaging/homebrew/units.toml");

#[test]
fn design_inventory_contains_exactly_the_eleven_exclusions() {
    let row = CUTOVER
        .lines()
        .find(|line| line.starts_with("| **Excluded Legacy Commands "))
        .expect("excluded legacy row");
    let cell = row.split('|').nth(2).expect("excluded items cell").trim();
    let mut items = Vec::new();
    let mut depth = 0;
    let mut start = 0;
    for (index, ch) in cell.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => depth -= 1,
            ',' if depth == 0 => {
                items.push(cell[start..index].trim());
                start = index + 1;
            }
            _ => {}
        }
    }
    items.push(cell[start..].trim());
    assert_eq!(
        items,
        [
            "`noko gateway ...` (`D12`)",
            "`riela-addon-worker` (`D14`/`D20`)",
            "`kaiba instance ...` (`D1`-`D13`)",
            "`graphql note-document` (`D1`-`D13`)",
            "`serve --note-api`",
            "`serve --note-root`",
            "`noko/apple-*` workflow plugins (`D16`)",
            "`package registry sync`",
            "`workflow run --workflow-json`",
            "`workflow run --workflow-json-file`",
            "deprecated alias binaries (`google-documents`, `google-marketing` reader alias)",
        ]
    );
    let section = COMMAND
        .split("### 1.2 Explicitly Excluded Legacy Commands and Options")
        .nth(1)
        .expect("excluded commands section")
        .split("\n---")
        .next()
        .expect("section end");
    let rows: Vec<_> = section
        .lines()
        .filter_map(|line| {
            let item = line.strip_prefix("| ")?.split(" | ").next()?;
            (!item.starts_with("Excluded Item") && !item.starts_with('-')).then_some(item)
        })
        .collect();
    assert_eq!(
        rows,
        [
            "Legacy tool-forwarding command family (D12/D15)",
            "Legacy container worker binary and custom RPC worker entrypoint",
            "`kaiba instance ...`, `graphql note-document`, `serve --note-api`, `serve --note-root`",
            "Apple built-in workflow plugins (`noko/apple-*`)",
            "`package registry sync`, `workflow run --workflow-json`, `workflow run --workflow-json-file`",
            "Deprecated alias binaries (`google-documents`, `google-marketing` reader alias)",
            "Per-command path override flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`), `--from-registry`, `workflow register --mutable`",
        ]
    );
}

fn rejected(args: &[&str]) {
    let sandbox = tempfile::tempdir().expect("sandbox");
    let home = sandbox.path().join("home");
    fs::create_dir(&home).expect("home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env_clear()
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_DATA_HOME", home.join("data"))
        .env("XDG_CACHE_HOME", home.join("cache"))
        .env("XDG_STATE_HOME", home.join("xdg-state"))
        .current_dir(sandbox.path())
        .output()
        .expect("run noko");
    let stderr = String::from_utf8(output.stderr).expect("UTF-8 stderr");
    let mut failures = Vec::new();
    if output.status.code() != Some(2) {
        failures.push(format!("exit code {:?}, expected 2", output.status.code()));
    }
    if !output.stdout.is_empty() {
        failures.push("stdout was not empty".to_owned());
    }
    let lower = stderr.to_ascii_lowercase();
    if !lower.contains("usage") {
        failures.push("stderr did not contain a usage message".to_owned());
    }
    for prohibited in ["gateway", "riela", "addon", "kaiba", "monja"] {
        if lower.contains(prohibited) {
            failures.push(format!("stderr contained prohibited term {prohibited}"));
        }
    }
    if fs::read_dir(home).expect("read home").next().is_some() {
        failures.push("files were created in home".to_owned());
    }
    assert!(
        failures.is_empty(),
        "{args:?}: {failures:?}; stderr: {stderr}"
    );
}

macro_rules! rejected_case {
    ($name:ident, $($arg:expr),+ $(,)?) => {
        #[test]
        fn $name() { rejected(&[$($arg),+]); }
    };
}
rejected_case!(gateway, "gateway", "list");
rejected_case!(addon_worker, "riela-addon-worker");
rejected_case!(kaiba_instance, "kaiba", "instance", "list");
rejected_case!(graphql_note_document, "graphql", "note-document");
rejected_case!(serve_note_api, "serve", "--note-api");
rejected_case!(serve_note_root, "serve", "--note-root", "notes");
rejected_case!(package_registry_sync, "package", "registry", "sync");
rejected_case!(workflow_json, "workflow", "run", "--workflow-json", "{}");
rejected_case!(
    workflow_json_file,
    "workflow",
    "run",
    "--workflow-json-file",
    "workflow.json"
);

fn unit_binaries() -> Vec<String> {
    let value: toml::Value = toml::from_str(UNITS).expect("units TOML");
    value["units"]
        .as_array()
        .expect("units array")
        .iter()
        .flat_map(|unit| {
            unit["binaries"]
                .as_array()
                .expect("binaries array")
                .iter()
                .map(|binary| binary.as_str().expect("binary name").to_owned())
        })
        .collect()
}

#[test]
fn removed_worker_and_alias_binaries_are_absent() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let binaries = unit_binaries();
    for name in [
        "riela-addon-worker",
        "google-documents",
        "noko-google-documents",
        "google-marketing",
        "noko-google-marketing",
    ] {
        assert!(!root.join("bins").join(name).exists(), "{name}");
        assert!(!binaries.iter().any(|binary| binary == name), "{name}");
    }
}

#[test]
fn apple_workflow_plugins_are_absent() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("crates/plugins");
    assert!(!root.join("apple/noko-plugin.toml").exists());
    for entry in fs::read_dir(root).expect("plugin directory") {
        let manifest = entry.expect("plugin entry").path().join("noko-plugin.toml");
        if manifest.exists() {
            let value: toml::Value = fs::read_to_string(&manifest)
                .expect("manifest")
                .parse()
                .expect("manifest TOML");
            let id = value["id"].as_str().expect("plugin id");
            assert!(
                !id.starts_with("apple") && !id.starts_with("noko/apple"),
                "{}: {id}",
                manifest.display()
            );
        }
    }
}
