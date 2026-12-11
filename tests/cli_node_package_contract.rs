use std::process::Command;

#[test]
fn node_install_rejects_workflow_package() {
    let home = tempfile::tempdir().unwrap();
    let package = home.path().join("package");
    std::fs::create_dir(&package).unwrap();
    std::fs::write(package.join("noko-package.json"), "{}").unwrap();
    for args in [
        vec![package.to_str().unwrap()],
        vec!["package"],
        vec!["example", "--source", package.to_str().unwrap()],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .current_dir(home.path())
            .args(["node", "install"])
            .args(args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2));
        assert!(String::from_utf8_lossy(&output.stderr).contains("noko package install <path>"));
    }
}
