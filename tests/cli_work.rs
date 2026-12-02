use std::process::Command;

#[test]
fn package_install_from_local_fixture() {
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("fixture");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("noko-plugin.toml"),
        "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n",
    )
    .unwrap();
    std::fs::write(source.join("payload"), "fixture contents").unwrap();
    let result = Command::new(env!("CARGO_BIN_EXE_noko"))
        .current_dir(root.path())
        .env("HOME", root.path())
        .args(["package", "install", "fixture"])
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(
        std::fs::read(root.path().join(".noko/packages/fixture/payload")).unwrap(),
        b"fixture contents"
    );
    assert!(root.path().join("noko-lock.json").exists());
}
