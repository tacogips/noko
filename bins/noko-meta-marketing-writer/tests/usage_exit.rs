use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    let plan = home.path().canonicalize().unwrap().join("plan.json");
    let plan_path = plan.to_str().unwrap();
    let common = ["--path", "123", "--body", "{}", "--plan-out", plan_path];
    for args in [
        [
            vec!["graph", "post", "--account", "123"],
            common.to_vec(),
            vec!["--unknown", "value"],
        ]
        .concat(),
        [vec!["graph", "post"], common.to_vec(), vec!["--account"]].concat(),
        [
            vec!["graph", "post"],
            common.to_vec(),
            vec!["--account", "--other"],
        ]
        .concat(),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        let combined = [output.stdout, output.stderr].concat();
        assert!(
            String::from_utf8_lossy(&combined).contains("invalidArgument"),
            "{args:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["graph", "post", "--account", "123"])
        .args(common)
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
}
