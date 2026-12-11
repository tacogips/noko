use noko_parity::sandbox::IsolatedHome;
use std::{fs, path::Path, process::Command};

fn quoted(path: &Path) -> String {
    serde_json::to_string(&path.to_string_lossy()).unwrap()
}

#[test]
fn runs_fake_products_and_writes_evidence() {
    let home = IsolatedHome::new(false).unwrap();
    let root = home.path("project");
    let cases = root.join("testdata/parity/features");
    fs::create_dir_all(&cases).unwrap();
    let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/fake-product.sh");
    let digest = ring::digest::digest(&ring::digest::SHA256, &fs::read(&fake).unwrap());
    let digest: String = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let product = |name: &str| {
        format!(
            "[{name}]\nname = \"{name}\"\nversion = \"test\"\nsource_rev = \"test\"\ninventory_rev = \"test\"\nbinary_path = {}\nsha256 = \"{digest}\"\nplatform = \"test\"\n",
            quoted(&fake)
        )
    };
    fs::write(
        root.join("testdata/parity/baseline.toml"),
        format!(
            "toolchain = \"test\"\nfixture_tree = \"testdata/parity\"\n{}{}",
            product("noko").replace(&format!("sha256 = \"{digest}\""), "sha256 = \"per-run\""),
            product("riela")
        ),
    )
    .unwrap();
    fs::write(
        cases.join("smoke.toml"),
        r#"
id = "smoke"
products = ["noko", "riela"]
netguard = "sandbox"
mocks = []
normalize = []
[[compare]]
projection = "/steps/0/exit"
rule = "equivalent"
[[steps]]
kind = "cli"
args = ["write"]
timeout_ms = 2000
"#,
    )
    .unwrap();
    let second = fs::read_to_string(cases.join("smoke.toml"))
        .unwrap()
        .replace("id = \"smoke\"", "id = \"other\"");
    fs::write(cases.join("other.toml"), second).unwrap();
    for args in [
        vec!["init", "-q"],
        vec!["add", "testdata"],
        vec![
            "-c",
            "user.name=Parity Test",
            "-c",
            "user.email=parity@example.invalid",
            "commit",
            "-qm",
            "fixture",
        ],
    ] {
        assert!(
            Command::new("git")
                .current_dir(&root)
                .args(args)
                .status()
                .unwrap()
                .success()
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-parity"))
        .current_dir(&root)
        .env("HOME", home.path("home"))
        .args(["run", "--case", "smok?,oth*", "--jobs", "1"])
        .output()
        .unwrap();
    let run_path = root.join(String::from_utf8_lossy(&output.stdout).trim());
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}\nmatrix: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
        fs::read_to_string(run_path.join("matrix.json")).unwrap_or_default()
    );
    let runs = root.join("target/parity/runs");
    let run = fs::read_dir(runs).unwrap().next().unwrap().unwrap().path();
    let matrix: serde_json::Value =
        serde_json::from_slice(&fs::read(run.join("matrix.json")).unwrap()).unwrap();
    assert_eq!(matrix["cases"].as_array().unwrap().len(), 2);
    for entry in matrix["cases"].as_array().unwrap() {
        assert_eq!(entry["revisions"]["noko"]["sha256"], digest);
        assert_eq!(entry["verdict"]["status"], "pass");
    }
    assert!(
        fs::read_to_string(run.join("SUMMARY.md"))
            .unwrap()
            .contains("Pass")
    );
    assert!(run.join("SUMMARY.md").is_file());
    assert!(run.join("noko/smoke/evidence.json").is_file());
    let evidence: serde_json::Value =
        serde_json::from_slice(&fs::read(run.join("noko/smoke/evidence.json")).unwrap()).unwrap();
    assert_eq!(evidence["binary_sha256"], digest);
    assert!(run.join("riela/smoke/evidence.json").is_file());
}

#[test]
fn coverage_help_lists_filter_options() {
    let output = Command::new(env!("CARGO_BIN_EXE_noko-parity"))
        .args(["coverage", "--help"])
        .output()
        .unwrap();
    assert!(output.status.success());
    let usage = String::from_utf8(output.stdout).unwrap();
    for option in ["--run", "--rows", "--area"] {
        assert!(usage.contains(option));
    }
}

#[test]
fn coverage_short_help_matches_long_help() {
    let run = |flag| {
        Command::new(env!("CARGO_BIN_EXE_noko-parity"))
            .args(["coverage", flag])
            .output()
            .unwrap()
    };
    let long = run("--help");
    let short = run("-h");
    assert!(long.status.success());
    assert!(
        short.status.success(),
        "{}",
        String::from_utf8_lossy(&short.stderr)
    );
    assert_eq!(short.stdout, long.stdout);
}
