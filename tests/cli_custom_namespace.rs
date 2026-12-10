use std::process::Command;

#[test]
fn plugin_link_rejects_reserved_custom_namespaces() {
    for (id, accepted) in [
        ("apple/x", false),
        ("kaiba/x", false),
        ("noko/apple-x", false),
        ("foo/report", true),
        ("foo/apple-x", true),
    ] {
        let home = tempfile::tempdir().unwrap();
        let home_path = home.path().canonicalize().unwrap();
        let source = tempfile::tempdir().unwrap();
        let source_path = source.path().canonicalize().unwrap();
        std::fs::create_dir(source.path().join("bin")).unwrap();
        std::fs::write(source.path().join("bin/run"), "fixture").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(
                source.path().join("bin/run"),
                std::fs::Permissions::from_mode(0o700),
            )
            .unwrap();
        }
        std::fs::write(
            source.path().join("noko-plugin.toml"),
            format!("id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[actions]]\nname='run'\nexecutable='bin/run'\nworkflow_ids=['{id}']\n"),
        )
        .unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["plugin", "link"])
            .arg(&source_path)
            .env("HOME", &home_path)
            .env("NOKO_STATE_DIR", home_path.join("state"))
            .current_dir(&home_path)
            .output()
            .unwrap();
        assert_eq!(output.status.success(), accepted, "{id}: {output:?}");
    }
}
