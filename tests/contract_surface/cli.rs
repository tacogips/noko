use noko::cli::toplevel::TopLevel;
use noko_surface::{Availability, Binding, SurfaceKind};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

fn help(path: &str, home: &std::path::Path) -> Result<String, String> {
    let capture = tempfile::tempdir().expect("help output directory");
    let stdout_path = capture.path().join("stdout");
    let stdout = std::fs::File::create(&stdout_path).expect("capture help");
    let stderr_path = capture.path().join("stderr");
    let stderr = std::fs::File::create(&stderr_path).expect("capture help errors");
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(path.split_whitespace().skip(1))
        .arg("--help")
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .stdout(Stdio::from(stdout))
        .stderr(Stdio::from(stderr))
        .spawn()
        .expect("run help");
    let deadline = Instant::now() + Duration::from_secs(15);
    let status = loop {
        if let Some(status) = child.try_wait().expect("wait for help") {
            break status;
        }
        if Instant::now() >= deadline {
            child.kill().expect("stop stalled help");
            child.wait().expect("reap stalled help");
            return Err("timed out after 15 seconds".to_owned());
        }
        std::thread::sleep(Duration::from_millis(5));
    };
    if !status.success() {
        let error = std::fs::read_to_string(stderr_path).expect("UTF-8 error");
        return Err(format!("exit {status}: {}", error.trim()));
    }
    let text = std::fs::read_to_string(stdout_path).expect("UTF-8 help");
    if text.is_empty() {
        return Err("empty help output".to_owned());
    }
    Ok(text
        .replace(env!("CARGO_PKG_VERSION"), "<VERSION>")
        .replace(&home.display().to_string(), "<HOME>"))
}

fn children(path: &str, help: &str) -> BTreeSet<String> {
    let mut result = BTreeSet::new();
    for line in help.lines() {
        let line = line.trim().strip_prefix("Usage: ").unwrap_or(line.trim());
        let Some(rest) = line
            .strip_prefix(path)
            .and_then(|rest| rest.strip_prefix(' '))
        else {
            continue;
        };
        let token = rest.split_whitespace().next().unwrap_or("");
        if (token.starts_with('<') && token.ends_with('>'))
            || (token.starts_with('{') && token.ends_with('}'))
        {
            let choices = &token[1..token.len() - 1];
            if choices.contains('|') {
                for choice in choices.split('|') {
                    if choice.chars().all(|c| c.is_ascii_lowercase() || c == '-') {
                        result.insert(format!("{path} {choice}"));
                    }
                }
            }
        } else if !token.is_empty()
            && token.chars().all(|c| c.is_ascii_lowercase() || c == '-')
            && !token.starts_with('-')
        {
            result.insert(format!("{path} {token}"));
        }
    }
    result
}

#[test]
fn cli_help_tree_contract() {
    let home = tempfile::tempdir().expect("sandbox");
    let catalog: BTreeSet<String> = noko_surface::catalog()
        .iter()
        .flat_map(|row| row.bindings.iter())
        .filter_map(|binding| match binding {
            Binding::Cli { path, .. } => Some((*path).to_owned()),
            _ => None,
        })
        .collect();
    let mut pending = VecDeque::from(["noko".to_owned()]);
    pending.extend(
        TopLevel::ALL
            .into_iter()
            .map(|top| format!("noko {}", top.name())),
    );
    for path in &catalog {
        let mut prefix = String::new();
        for word in path.split_whitespace() {
            if !prefix.is_empty() {
                prefix.push(' ');
            }
            prefix.push_str(word);
            pending.push_back(prefix.clone());
        }
    }
    let mut visited = BTreeSet::new();
    let mut live = BTreeMap::new();
    let mut failures = BTreeMap::new();
    while let Some(path) = pending.pop_front() {
        if !visited.insert(path.clone()) {
            continue;
        }
        // Retired commands remain usage errors, and option-bearing catalog
        // bindings are not command paths on which to append --help.
        let words: Vec<_> = path.split_whitespace().skip(1).collect();
        if words.iter().any(|word| word.starts_with('-'))
            || noko::cli::superseded::SUPERSEDED
                .iter()
                .any(|entry| words.starts_with(entry.shape))
        {
            continue;
        }
        match help(&path, home.path()) {
            Ok(text) => {
                pending.extend(children(&path, &text));
                live.insert(path, text);
            }
            Err(error) => {
                failures.insert(path, error);
            }
        }
    }
    let leaves: BTreeSet<_> = live
        .keys()
        .filter(|path| {
            !live.keys().any(|other| {
                other
                    .strip_prefix(path.as_str())
                    .is_some_and(|rest| rest.starts_with(' '))
            })
        })
        .cloned()
        .collect();
    let mut snapshot = String::new();
    for (path, text) in &live {
        let hash = ring::digest::digest(&ring::digest::SHA256, text.as_bytes());
        let hex: String = hash
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        snapshot.push_str(&format!("{path}\t{hex}\n"));
    }
    snapshot.push_str("\n[leaves]\n");
    for leaf in &leaves {
        snapshot.push_str(leaf);
        snapshot.push('\n');
    }
    let timeouts: Vec<_> = failures
        .iter()
        .filter(|(_, error)| error.starts_with("timed out"))
        .collect();
    assert!(
        timeouts.is_empty(),
        "help invocation timed out; refusing to bless an incomplete tree: {timeouts:?}"
    );
    super::compare_contract("cli-help-tree.txt", &snapshot);
    let live_paths: BTreeSet<_> = live.keys().cloned().collect();
    let missing: Vec<_> = catalog.difference(&live_paths).collect();
    let uncatalogued: Vec<_> = leaves.difference(&catalog).collect();
    let ledger: toml::Value = std::fs::read_to_string(
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/contracts/gaps.toml"),
    )
    .expect("gap ledger")
    .parse()
    .expect("gap ledger TOML");
    let listed = |key: &str| -> Vec<String> {
        ledger[key]
            .as_array()
            .expect("gap array")
            .iter()
            .map(|value| value.as_str().expect("gap string").to_owned())
            .collect()
    };
    assert_eq!(
        missing.into_iter().cloned().collect::<Vec<_>>(),
        listed("missing_catalog_paths"),
        "catalog gap changed or became stale"
    );
    assert_eq!(
        uncatalogued.into_iter().cloned().collect::<Vec<_>>(),
        listed("uncatalogued_live_leaves"),
        "live leaf gap changed or became stale"
    );
    let listed_failures: BTreeMap<String, String> = ledger["help_failures"]
        .as_table()
        .expect("help failures table")
        .iter()
        .map(|(path, reason)| (path.clone(), reason.as_str().expect("reason").to_owned()))
        .collect();
    assert!(
        listed_failures.is_empty(),
        "help failure ledger must be empty"
    );
    assert!(failures.is_empty(), "help failures: {failures:?}");
}

#[test]
fn catalogued_leaf_help_precedes_argument_parsing() {
    let home = tempfile::tempdir().expect("sandbox");
    for flag in ["-h", "--help"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["board", "create", flag])
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .output()
            .expect("run help");
        assert!(output.status.success(), "{output:?}");
        let text = String::from_utf8_lossy(&output.stdout);
        assert!(text.contains("Usage: noko board create"));
        assert!(text.contains("--title"));
    }
    for args in [
        ["board", "show", "--help", "some-id"],
        ["board", "show", "some-id", "-h"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .output()
            .expect("run leaf help with operand");
        assert!(output.status.success(), "{output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("Usage: noko board show <id>"));
    }
    let unknown = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["board", "unknown", "--help"])
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .output()
        .expect("run unknown command");
    assert_eq!(unknown.status.code(), Some(2));
}

#[test]
fn board_leaf_help_shows_required_positionals() {
    let home = tempfile::tempdir().expect("sandbox");
    for (action, positionals) in [
        ("show", "<id>"),
        ("move", "<id>"),
        ("locate", "<id>"),
        ("unlocate", "<id>"),
        ("status", "<id> <status>"),
        ("comment", "<id>"),
        ("promote", "<comment-id>"),
        ("link", "<id>"),
        ("view", "<parent-id | topic:slug>"),
    ] {
        for flag in ["-h", "--help"] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko"))
                .args(["board", action, flag])
                .env("HOME", home.path())
                .env("NOKO_STATE_DIR", home.path().join("state"))
                .output()
                .expect("run leaf help");
            assert!(output.status.success(), "{action}: {output:?}");
            assert!(
                String::from_utf8_lossy(&output.stdout).contains(positionals),
                "{action}"
            );
        }
    }
}

#[test]
fn sandbox_run_unavailable_backend_fails_closed() {
    let operation = noko_surface::catalog()
        .iter()
        .find(|operation| operation.id == "sandbox.run")
        .expect("sandbox operation");
    assert!(operation.bindings.is_empty());
    assert!(
        operation
            .availability
            .iter()
            .any(|(surface, availability)| {
                *surface == SurfaceKind::Cli && matches!(availability, Availability::Blocked { .. })
            })
    );
    let root =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("target/IMPL-07/tmp/sandboxrun");
    std::fs::create_dir_all(&root).expect("temporary root");
    let home = tempfile::tempdir_in(root).expect("sandbox");
    let home_path = home.path().canonicalize().expect("canonical home");
    let backend = if cfg!(target_os = "macos") {
        "bubblewrap"
    } else {
        "seatbelt"
    };
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args([
            "sandbox",
            "run",
            "--backend",
            backend,
            "--",
            "/usr/bin/printf",
            "unexpected",
        ])
        .env("HOME", &home_path)
        .env("NOKO_STATE_DIR", home_path.join("state"))
        .output()
        .expect("run unavailable backend");
    assert_eq!(output.status.code(), Some(125));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8_lossy(&output.stderr).contains("sandbox"));
}

#[test]
fn plugin_config_leaf_help_shows_parser_grammar() {
    let home = tempfile::tempdir().expect("sandbox");
    for (leaf, grammar) in [
        ("show", "config show"),
        ("deny", "config deny <rule>"),
        ("allow", "config allow <rule>"),
        ("set-auto-install", "config set-auto-install VALUE"),
        ("set-sandbox", "config set-sandbox VALUE [--release <id>]"),
        ("set-egress", "config set-egress --release <id>"),
    ] {
        for flag in ["-h", "--help"] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko"))
                .args(["plugin", "config", leaf, flag])
                .env("HOME", home.path())
                .env("NOKO_STATE_DIR", home.path().join("state"))
                .output()
                .expect("run plugin config help");
            assert!(output.status.success(), "{leaf}: {output:?}");
            assert!(
                String::from_utf8_lossy(&output.stdout).contains(grammar),
                "{leaf}"
            );
        }
    }
}

#[test]
fn option_binding_has_parent_leaf_help_and_retired_shapes_remain_retired() {
    let home = tempfile::tempdir().expect("sandbox");
    // This catalog binding describes an option of `workflow versions`, not
    // a command named `--before-snapshot`.
    assert!(
        noko::cli::inventory::cli_inventory()
            .iter()
            .any(|(path, _)| *path == "noko workflow versions --before-snapshot")
    );
    for flag in ["-h", "--help"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["workflow", "versions", flag])
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .output()
            .expect("run leaf help");
        assert!(output.status.success(), "{output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("noko workflow versions"));
        for retired in noko::cli::superseded::SUPERSEDED {
            let output = Command::new(env!("CARGO_BIN_EXE_noko"))
                .args(retired.shape)
                .arg(flag)
                .env("HOME", home.path())
                .env("NOKO_STATE_DIR", home.path().join("state"))
                .output()
                .expect("run retired shape");
            assert_eq!(
                output.status.code(),
                Some(2),
                "{:?}: {output:?}",
                retired.shape
            );
        }
    }
}

#[test]
fn positional_leaf_help_describes_required_operands() {
    let home = tempfile::tempdir().expect("sandbox");
    for (path, operand) in [
        ("noko workflow run", "<workflow>"),
        ("noko workflow register", "<path>"),
        ("noko workflow update", "<source>"),
        ("noko auth invite", "<name>"),
        ("noko auth revoke-key", "<credential-id>"),
        ("noko drone answer", "<id>"),
        ("noko plugin install", "<plugin>"),
        ("noko topic show", "<slug>"),
        ("noko specialist submit", "<id>"),
        ("noko specialist status", "<id>"),
        ("noko specialist cancel", "<id>"),
        ("noko specialist execute", "<id>"),
        ("noko sandbox container register", "<name>"),
        ("noko sandbox container remove", "<name>"),
        ("noko sandbox container default", "<name>"),
        ("noko sandbox container show", "[name]"),
        ("noko loop promote", "<workflow>"),
        ("noko loop findings", "<session-id>"),
        ("noko loop recover", "<session-id>"),
        ("noko loop baseline set", "--session"),
        ("noko loop baseline clear", "[options]"),
        ("noko loop history", "[options]"),
        ("noko loop regress", "[options]"),
        ("noko graphql replay-communication", "<communication-id>"),
        ("noko graphql retry-communication", "<communication-id>"),
        (
            "noko graphql retry-communication-delivery",
            "<communication-id>",
        ),
        ("noko graphql send-manager-message", "--message"),
        ("noko workflow consolidate", "--replacement"),
        ("noko voice listen", "--inbox"),
        ("noko routine create", "--schedule"),
        ("noko knowledge add", "--library"),
        ("noko knowledge attach", "--file"),
        ("noko knowledge update", "--expected-revision"),
        ("noko graphql execute", "--query-file"),
        ("noko gql execute", "--query-file"),
        ("noko gql session", "<session-id>"),
        ("noko board create", "--title"),
        ("noko plugin action", "<action>"),
        ("noko plugin exec", "--list"),
    ] {
        let text = help(path, home.path()).expect("leaf help");
        assert!(text.contains(operand), "{path}: {text}");
        assert!(!text.contains("[arguments]"), "{path}: {text}");
    }
}

#[test]
fn runtime_required_operands_are_in_leaf_help() {
    let temp_root = std::env::temp_dir().canonicalize().expect("temporary root");
    let home = tempfile::Builder::new()
        .prefix("noko-help-")
        .tempdir_in(temp_root)
        .expect("sandbox");
    for (path, args, error, required) in [
        (
            "noko provider save",
            vec!["provider", "save", "sample"],
            "invalid catalog arguments",
            vec!["--driver"],
        ),
        (
            "noko drone answer",
            vec!["drone", "answer", "sample", "--request", "request"],
            "exactly one of --option or --text",
            vec!["--request", "--option", "--text"],
        ),
        (
            "noko specialist submit",
            vec!["specialist", "submit", "id"],
            "--workflow is required",
            vec!["--workflow", "--specialist-config"],
        ),
        (
            "noko task takeover",
            vec!["task", "takeover", "id"],
            "requires --endpoint",
            vec!["--endpoint", "--auth-token-env"],
        ),
        (
            "noko task serve",
            vec!["task", "serve"],
            "requires --takeover",
            vec!["--takeover", "--endpoint", "--auth-token-env"],
        ),
        (
            "noko task reconcile",
            vec!["task", "reconcile"],
            "--expired-leases is required",
            vec!["--expired-leases"],
        ),
        (
            "noko package install",
            vec!["package", "install"],
            "missing package source",
            vec!["<source>", "--source", "--locked"],
        ),
        (
            "noko package registry add",
            vec!["package", "registry", "add"],
            "expected registry ID",
            vec!["<id>", "<url>", "--registry-url"],
        ),
        (
            "noko package temp-run",
            vec!["package", "temp-run"],
            "expected one package argument",
            vec!["<package>"],
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .current_dir(home.path())
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .output()
            .expect("run command without required operands");
        assert!(!output.status.success(), "{path}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(error),
            "{path}: {output:?}"
        );
        let text = help(path, home.path()).expect("leaf help");
        for operand in required {
            assert!(text.contains(operand), "{path}: missing {operand}: {text}");
        }
    }
}

#[test]
fn task_list_only_options_are_described_by_the_matching_leaf() {
    let home = tempfile::tempdir().expect("sandbox");
    let group = help("noko task", home.path()).expect("task help");
    assert!(group.contains("List options: --output text|json --limit N"));
    let list = help("noko task list", home.path()).expect("task list help");
    assert!(list.contains("--output text|json"));
    assert!(list.contains("--limit N"));
    let show = help("noko task show", home.path()).expect("task show help");
    assert!(!show.contains("--output"));
    assert!(!show.contains("--limit"));
    for flag in ["--output", "--limit"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["task", "show", "task-1", flag, "1"])
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .output()
            .expect("run task show");
        assert_eq!(output.status.code(), Some(2), "{flag}: {output:?}");
    }
}
