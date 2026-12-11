use noko_parity::sandbox::IsolatedHome;
use std::{fs, os::unix::fs::symlink, path::Path, process::Command};

#[test]
fn area_selection_scopes_overlay_errors_and_counts_all_rows() {
    let home = IsolatedHome::new(false).unwrap();
    let root = home.path("project");
    let source = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .unwrap();
    fs::create_dir_all(root.join("testdata/parity/inventory/map")).unwrap();
    fs::create_dir_all(root.join("testdata/parity/features/good")).unwrap();
    fs::create_dir_all(root.join("testdata/parity/features/bad")).unwrap();
    fs::create_dir_all(root.join("testdata/parity/features/scenario-only")).unwrap();
    for path in ["crates", "bins", "src", "design-docs"] {
        symlink(source.join(path), root.join(path)).unwrap();
    }
    symlink(source.join("testdata/audit"), root.join("testdata/audit")).unwrap();
    let trees: serde_json::Value =
        serde_json::from_slice(&fs::read(source.join("testdata/audit/trees.json")).unwrap())
            .unwrap();
    let vemna = source.join("../vemna").canonicalize().unwrap();
    let riela = vemna.join("tmp/upstream/riela-53f3a229");
    symlink(riela, home.path("riela")).unwrap();
    let revision = trees["riela"]["revision"].as_str().unwrap();
    let fake = source.join("crates/tooling/noko-parity/tests/fixtures/fake-product.sh");
    let hash = ring::digest::digest(&ring::digest::SHA256, &fs::read(&fake).unwrap());
    let digest: String = hash.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let binary = serde_json::to_string(&fake.to_string_lossy()).unwrap();
    let product = |name: &str, sha: &str| {
        format!(
            "[{name}]\nname='{name}'\nversion='test'\nsource_rev='{revision}'\ninventory_rev='{revision}'\nbinary_path={binary}\nsha256='{sha}'\nplatform='test'\n"
        )
    };
    fs::write(
        root.join("testdata/parity/baseline.toml"),
        format!(
            "toolchain='test'\nfixture_tree='test'\n{}{}",
            product("noko", "per-run"),
            product("riela", &digest)
        ),
    )
    .unwrap();
    let row = |id: &str, case: &str| {
        format!(
            "[[row]]\nid='surface:{id}'\nkind='feature'\nplatforms=['test']\nscenarios=['{case}']\ncomparison='equivalent'\nwave='now'\n[row.upstream]\nentry='test'\n[row.noko]\nsurface_op_id='{id}'\nentry='test'\n"
        )
    };
    fs::write(
        root.join("testdata/parity/inventory/features.toml"),
        format!(
            "{}{}{}",
            row("ask.activity", "good-case"),
            row("ask.cancel", "bad-case"),
            row("ask.confirm", "scenario-case")
        ),
    )
    .unwrap();
    fs::write(
        root.join("testdata/parity/inventory/plugins.toml"),
        "row=[]\n",
    )
    .unwrap();
    fs::write(
        root.join("testdata/parity/inventory/map/good.toml"),
        "[[mapping]]\nid='surface:ask.activity'\nscenarios=['good-case']\n",
    )
    .unwrap();
    fs::write(
        root.join("testdata/parity/inventory/map/bad.toml"),
        "[[mapping]]\nid='surface:ask.cancel'\n",
    )
    .unwrap();
    for (dir, id) in [
        ("good", "good-case"),
        ("bad", "bad-case"),
        ("scenario-only", "scenario-case"),
    ] {
        fs::write(root.join(format!("testdata/parity/features/{dir}/{id}.toml")), format!("id='{id}'\nproducts=['noko','riela']\nnetguard='sandbox'\nmocks=[]\nnormalize=[]\n[[steps]]\nkind='cli'\nargs=['test']\ntimeout_ms=1000\n[[compare]]\nprojection='/steps/0/exit'\nrule='equivalent'\n")).unwrap();
    }
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko-parity"))
            .current_dir(&root)
            .args(args)
            .arg("--vemna-root")
            .arg(&vemna)
            .output()
            .unwrap()
    };
    let good = run(&["coverage", "--area", "good"]);
    let stdout = String::from_utf8_lossy(&good.stdout);
    let stderr = String::from_utf8_lossy(&good.stderr);
    assert!(good.status.success(), "stdout: {stdout}\nstderr: {stderr}");
    assert!(
        stderr.contains("warning: testdata/parity/inventory/map/bad.toml"),
        "{stderr}"
    );
    for args in [&["coverage", "--area", "bad"][..], &["coverage"][..]] {
        let output = run(args);
        assert!(!output.status.success());
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("testdata/parity/inventory/map/bad.toml")
        );
    }
    for args in [
        vec!["coverage", "--rows", "surface:ask.activity"],
        vec![
            "coverage",
            "--rows",
            "surface:ask.activity",
            "--area",
            "good",
        ],
    ] {
        let output = run(&args);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{stderr}");
        assert!(
            stderr.contains("warning: testdata/parity/inventory/map/bad.toml"),
            "{stderr}"
        );
    }
    for args in [
        vec!["coverage", "--rows", "surface:ask.cancel"],
        vec!["coverage", "--rows", "surface:ask.cancel", "--area", "bad"],
    ] {
        let output = run(&args);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success(), "{stderr}");
        assert!(
            stderr.contains("testdata/parity/inventory/map/bad.toml"),
            "{stderr}"
        );
    }
    for args in [
        vec!["coverage", "--rows", "surface:missing"],
        vec!["coverage", "--area", "missing"],
        vec!["coverage", "--rows", "surface:ask.cancel", "--area", "good"],
    ] {
        let output = run(&args);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success(), "{stderr}");
        assert!(
            stderr.contains("--rows") || stderr.contains("--area"),
            "{stderr}"
        );
    }
    fs::write(
        root.join("testdata/parity/features/bad/bad-case.toml"),
        "id='bad-case'\ninvalid = [\n",
    )
    .unwrap();
    for args in [
        vec!["coverage", "--rows", "surface:ask.activity"],
        vec![
            "coverage",
            "--rows",
            "surface:ask.activity",
            "--area",
            "good",
        ],
    ] {
        let output = run(&args);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{stderr}");
        assert!(
            stderr.contains("warning: testdata/parity/features/bad/bad-case.toml"),
            "{stderr}"
        );
    }
    for args in [
        vec!["coverage", "--rows", "surface:ask.cancel"],
        vec!["coverage", "--rows", "surface:ask.cancel", "--area", "bad"],
        vec!["coverage", "--area", "bad"],
    ] {
        let output = run(&args);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(!output.status.success(), "{stderr}");
        assert!(
            stderr.contains("testdata/parity/features/bad/bad-case.toml"),
            "{stderr}"
        );
        assert!(
            !stderr.contains("warning: testdata/parity/features/bad/bad-case.toml"),
            "{stderr}"
        );
    }
    let output = run(&["coverage", "--area", "scenario-only"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("coverage totals: 3 rows, 1 selected;")
    );
}
