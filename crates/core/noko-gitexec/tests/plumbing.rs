#[test]
fn plumbing_rejects_unreviewed_commands_and_options() {
    use noko_gitexec::GitPlumbing;
    for words in [
        vec!["status"],
        vec!["push", "origin"],
        vec!["fetch"],
        vec!["diff", "--cached"],
        vec!["hash-object", "-w", "--stdin"],
        vec!["-c", "core.hooksPath=/tmp", "write-tree"],
        vec!["rev-parse", "--help"],
        vec!["update-ref", "--stdin"],
        vec!["update-index", "-z", "--index-info"],
    ] {
        let args: Vec<String> = words.into_iter().map(str::to_owned).collect();
        assert!(GitPlumbing::try_from(args.as_slice()).is_err());
    }
}

#[test]
fn stage_index_entry_validates_bound_input() {
    use noko_gitexec::GitPlumbing;
    let oid = "a".repeat(40);
    for path in ["-notes.md", "notes,2026.md", "-notes,2026.md"] {
        assert!(GitPlumbing::stage_index_entry("100644", &oid, 40, path).is_ok());
    }
    for mode in ["120000", "100600"] {
        assert!(GitPlumbing::stage_index_entry(mode, &oid, 40, "file").is_err());
    }
    for bad in ["a".repeat(39), "A".repeat(40), "g".repeat(40)] {
        assert!(GitPlumbing::stage_index_entry("100644", &bad, 40, "file").is_err());
    }
    assert!(GitPlumbing::stage_index_entry("100644", &oid, 39, "file").is_err());
    for path in [
        "",
        "/abs",
        ":foo",
        "../escape",
        ".git/config",
        "x\0y",
        "x\ry",
        "x\ny",
        "a//b",
        "a/./b",
    ] {
        assert!(
            GitPlumbing::stage_index_entry("100644", &oid, 40, path).is_err(),
            "{path:?}"
        );
    }
}

#[test]
fn plumbing_accepts_supported_exact_shapes() {
    use noko_gitexec::GitPlumbing;
    for words in [
        vec!["hash-object", "-w", "--no-filters", "--stdin"],
        vec![
            "update-index",
            "--add",
            "--cacheinfo",
            "100644",
            "abc",
            "file",
        ],
        vec!["update-index", "--force-remove", "--", "file"],
        vec!["read-tree", "-m", "-i", "old", "new"],
        vec!["commit-tree", "tree", "-p", "parent"],
        vec![
            "diff",
            "--cached",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--name-only",
            "-z",
            "parent",
            "--",
        ],
        vec![
            "diff-index",
            "--cached",
            "--no-renames",
            "--name-only",
            "-z",
            "tree",
            "--",
            "file",
        ],
        vec!["ls-files", "-v", "-z", "--", "file"],
        vec!["check-attr", "-z", "--stdin", "filter"],
        vec![
            "log",
            "-g",
            "-n",
            "64",
            "-z",
            "--format=%H%x00%gs",
            "refs/heads/main",
            "--",
        ],
    ] {
        let args: Vec<String> = words.into_iter().map(str::to_owned).collect();
        assert!(GitPlumbing::try_from(args.as_slice()).is_ok(), "{args:?}");
    }
}
