use std::process::Command;

fn reference_help(document: &str) -> Vec<&str> {
    let mut fenced = false;
    document
        .lines()
        .filter_map(|line| {
            let line = line.trim_end();
            if line == "```text" {
                fenced = true;
                Some(line)
            } else if line == "```" && fenced {
                fenced = false;
                Some(line)
            } else if fenced || line.starts_with("## ") {
                Some(line)
            } else {
                None
            }
        })
        .collect()
}

#[test]
fn command_reference_matches_live_help() {
    let home = tempfile::tempdir().expect("temporary home");
    let inventory =
        std::fs::read_to_string("testdata/contracts/cli-help-tree.txt").expect("help inventory");
    let mut rendered = String::from("# noko command reference\n\n");
    for line in inventory.lines().take_while(|line| *line != "[leaves]") {
        let Some((path, _)) = line.split_once('\t') else {
            continue;
        };
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(path.split_whitespace().skip(1))
            .arg("--help")
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .output()
            .expect("run help");
        assert!(output.status.success(), "{path}: {output:?}");
        let help = String::from_utf8(output.stdout)
            .expect("UTF-8 help")
            .replace(env!("CARGO_PKG_VERSION"), "<VERSION>")
            .replace(&home.path().display().to_string(), "<HOME>");
        assert!(!help.is_empty(), "empty help for {path}");
        rendered.push_str(&format!("## {path}\n\n```text\n{help}```\n\n"));
    }
    let documented = std::fs::read_to_string("docs/commands/noko.md").expect("command reference");
    assert_eq!(
        reference_help(&documented),
        reference_help(&rendered),
        "command reference differs from live help"
    );
}
