#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use noko::cli::toplevel::TopLevel;
use std::{
    collections::BTreeSet,
    fs,
    process::{Command, Output},
};

fn skill(name: &str) -> Vec<u8> {
    fs::read(format!(
        "{}/skills/{name}/SKILL.md",
        env!("CARGO_MANIFEST_DIR")
    ))
    .unwrap()
}

fn check_output(output: &Output, name: &str) {
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert!(output.stderr.is_empty(), "{output:?}");
    assert_eq!(output.stdout, skill(name));
}

fn run(args: &[&str]) -> Output {
    IsolatedNokoEnv::new()
        .command()
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn root_and_all_top_level_commands_emit_exact_embedded_skill_and_valid_frontmatter() {
    for (name, command) in std::iter::once(("noko".to_owned(), None)).chain(
        TopLevel::ALL
            .into_iter()
            .map(|top| (format!("noko-{}", top.name()), Some(top.name()))),
    ) {
        let args = command.map_or_else(|| vec!["--skill"], |c| vec![c, "--skill"]);
        let output = run(&args);
        check_output(&output, &name);
        let text = std::str::from_utf8(&output.stdout).unwrap();
        let front = text
            .strip_prefix("---\n")
            .unwrap()
            .split_once("\n---\n")
            .unwrap()
            .0;
        let mut lines = front.lines();
        assert_eq!(lines.next(), Some(format!("name: {name}").as_str()));
        let description = lines.next().unwrap().strip_prefix("description: ").unwrap();
        assert!(!description.trim().is_empty());
        assert!(
            !description.contains(": ")
                && !description
                    .starts_with(['[', '{', '&', '*', '!', '|', '>', '@', '`', '%', '#'])
        );
        assert_eq!(lines.next(), None);
    }
    let gql = String::from_utf8(run(&["gql", "--skill"]).stdout).unwrap();
    for route in [
        "manager-session",
        "send-manager-message",
        "replay-communication",
        "retry-communication-delivery",
        "retry-communication",
    ] {
        assert!(gql.contains(route), "{route}");
    }
}

#[test]
fn nested_subcommands_emit_original_command_family_skill() {
    for path in [
        "workflow show",
        "workflow definition history",
        "workflow package install",
        "workflow package registry remove",
        "package registry add",
        "package registry remove",
        "events schedules list",
        "plugin config set-sandbox",
        "sandbox container list",
        "sandbox run",
        "config set",
        "routine list",
        "board create",
        "graphql send-manager-message",
        "gql send-manager-message",
        "gql manager-session",
        "hook gemini",
        "model show",
        "provider save",
    ] {
        let mut args: Vec<_> = path.split_whitespace().collect();
        args.push("--skill");
        check_output(&run(&args), &format!("noko-{}", args[0]));
    }
}

const ROUTES: &[&[&str]] = &[
    &["--skill"],
    &["workflow", "--skill"],
    &["workflow", "show", "--skill"],
    &["sandbox", "run", "--skill"],
    &["package", "registry", "remove", "--skill"],
    &["workflow", "package", "registry", "remove", "--skill"],
    &["graphql", "send-manager-message", "--skill"],
    &["gql", "send-manager-message", "--skill"],
    &["run", "--skill"],
    &["config", "--skill"],
];

fn isolated_command(root: &std::path::Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_noko"));
    for (key, _) in std::env::vars_os() {
        if key
            .to_str()
            .is_some_and(|s| s.starts_with("NOKO_") || s == "RIELA_GIT_EXECUTABLE")
        {
            cmd.env_remove(key);
        }
    }
    cmd.current_dir(root);
    cmd
}

fn check_routes(root: &std::path::Path, mode: &str) {
    for args in ROUTES {
        let mut cmd = isolated_command(root);
        if mode == "relative" {
            cmd.env_remove("HOME")
                .env("XDG_CONFIG_HOME", "relative/bad");
        } else {
            cmd.env("HOME", root).env("XDG_CONFIG_HOME", root);
        }
        let name = if args[0] == "--skill" {
            "noko".to_owned()
        } else {
            format!("noko-{}", args[0])
        };
        check_output(&cmd.args(*args).output().unwrap(), &name);
    }
}

#[test]
fn skill_has_zero_side_effects_in_empty_and_malformed_environments() {
    for mode in ["empty", "relative"] {
        let temp = tempfile::tempdir().unwrap();
        check_routes(temp.path(), mode);
        assert_eq!(fs::read_dir(temp.path()).unwrap().count(), 0);
    }
    for mode in ["malformed", "insecure"] {
        let temp = tempfile::tempdir().unwrap();
        let config_dir = temp.path().join("noko");
        fs::create_dir(&config_dir).unwrap();
        let config = config_dir.join("config.toml");
        let contents = if mode == "malformed" {
            "[invalid\n"
        } else {
            "[paths]\n"
        };
        fs::write(&config, contents).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&config, fs::Permissions::from_mode(0o644)).unwrap();
        }
        check_routes(temp.path(), mode);
        assert_eq!(fs::read_to_string(&config).unwrap(), contents);
        assert_eq!(fs::read_dir(temp.path()).unwrap().count(), 1);
        assert_eq!(fs::read_dir(config_dir).unwrap().count(), 1);
    }
}

#[test]
fn graphql_and_gql_literal_message_skill_delivers_normally() {
    use noko_session::{SessionId, SessionStatus, SessionStore};
    for alias in ["graphql", "gql"] {
        let home = IsolatedNokoEnv::new();
        let flow = home.root().join(".noko/workflows/fixture");
        fs::create_dir_all(&flow).unwrap();
        fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"one","kind":"projection"},{"id":"two","kind":"projection"}],"steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"}],"transitions":[{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}}]}"#).unwrap();
        home.register_workflow_path(&flow);
        let launch = home.command().args(["graphql", "execute", "--query", r#"mutation { executeWorkflow(input: {workflowName: "fixture", maxSteps: 1}) { sessionId status } }"#]).output().unwrap();
        let value: serde_json::Value =
            serde_json::from_slice(&launch.stdout).unwrap_or_else(|e| panic!("{e}: {launch:?}"));
        let id = value["data"]["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap();
        let session_id = SessionId::new(id).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open_db_file(home.database_path()).unwrap(),
        );
        let mut snapshot = store.load(&session_id).unwrap();
        snapshot.status = SessionStatus::Suspended;
        store.save(&snapshot).unwrap();
        drop(store);
        let output = home
            .command()
            .args([
                alias,
                "send-manager-message",
                "--workflow",
                "fixture",
                "--execution",
                id,
                "--message",
                "--skill",
            ])
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let message_id = result["managerMessageId"].as_str().unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open_db_file(home.database_path()).unwrap(),
        );
        let messages = store
            .manager_messages(&session_id, noko_workflow::LOCAL_OWNER)
            .unwrap();
        assert!(
            messages
                .iter()
                .any(|message| message.communication_id.as_str() == message_id
                    && message.payload["message"] == "--skill"),
            "{messages:?}"
        );
        home.set_config("[malformed\n");
        check_output(
            &home
                .command()
                .args([alias, "send-manager-message", "--skill"])
                .output()
                .unwrap(),
            &format!("noko-{alias}"),
        );
    }
}

#[cfg(target_os = "macos")]
#[test]
fn plugin_exec_forwards_literal_skill_operand_after_separator() {
    use std::os::unix::fs::PermissionsExt;
    let home = IsolatedNokoEnv::new();
    let source = tempfile::tempdir().unwrap();
    fs::create_dir(source.path().join("bin")).unwrap();
    let executable = source.path().join("bin/run");
    fs::write(
        &executable,
        "#!/bin/sh\n[ \"$#\" -eq 1 ] && [ \"$1\" = \"--skill\" ] || exit 42\nexit 37\n",
    )
    .unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(source.path().join("noko-plugin.toml"), "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='reader'\nexecutable='bin/run'\nflags=[]\n").unwrap();
    let linked = home
        .command()
        .args(["plugin", "link"])
        .arg(source.path().canonicalize().unwrap())
        .current_dir(home.home_dir().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(linked.status.success(), "{linked:?}");
    let output = home
        .command()
        .args(["plugin", "exec", "reader", "--", "--skill"])
        .current_dir(source.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(37), "{output:?}");
    assert_ne!(output.stdout, skill("noko-plugin"));
}

#[test]
fn wildcard_quoted_token_precedence_and_retired_command_rejections() {
    for args in [
        &["workflow", "definition", "typo", "--skill"][..],
        &["workflow", "definition history", "--skill"],
        &["--skill", "extra"],
        &["board", "unknown", "--skill"],
        &["workflow", "show", "--skill", "extra"],
        &["unknown-cmd", "--skill"],
        &["--", "--skill"],
        &["__noko-node-worker", "--skill"],
        &["run", "--remote", "--skill"],
        &["send", "--bot", "x", "--skill"],
    ] {
        let output = run(args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(output.stdout.is_empty(), "{args:?}: {output:?}");
    }
    let intent = run(&["intent", "--skill"]);
    assert_eq!(intent.status.code(), Some(2));
    assert_ne!(intent.stdout, skill("noko"));
    for retired in noko::cli::superseded::SUPERSEDED {
        let mut args = retired.shape.to_vec();
        args.push("--skill");
        let output = run(&args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(output.stdout.is_empty());
    }
    for args in [
        &["--skill", "--help"][..],
        &["--help", "--skill"],
        &["workflow", "--help", "--skill"],
        &["workflow", "--skill", "--help"],
        &["workflow", "show", "--help", "--skill"],
    ] {
        let output = run(args);
        assert_eq!(output.status.code(), Some(0), "{args:?}: {output:?}");
        let text = String::from_utf8(output.stdout).unwrap();
        assert!(
            text.to_ascii_lowercase().contains("usage"),
            "{args:?}: {text}"
        );
        assert!(!text.starts_with("---\n"));
    }
}

#[test]
fn disk_to_cli_bijection_and_skill_hygiene() {
    let expected: BTreeSet<String> = std::iter::once("noko".to_owned())
        .chain(
            TopLevel::ALL
                .into_iter()
                .map(|t| format!("noko-{}", t.name())),
        )
        .collect();
    assert_eq!(expected.len(), 43);
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("skills");
    let actual: BTreeSet<String> = fs::read_dir(root)
        .unwrap()
        .map(|entry| {
            let entry = entry.unwrap();
            assert!(entry.file_type().unwrap().is_dir());
            let children: Vec<_> = fs::read_dir(entry.path())
                .unwrap()
                .map(|v| v.unwrap().file_name())
                .collect();
            assert_eq!(children, [std::ffi::OsString::from("SKILL.md")]);
            entry.file_name().into_string().unwrap()
        })
        .collect();
    assert_eq!(actual, expected);
    let embedded: BTreeSet<_> = noko::skills::ALL
        .iter()
        .map(|e| e.name.to_owned())
        .collect();
    assert_eq!(embedded, expected);
    for entry in noko::skills::ALL {
        let bytes = skill(entry.name);
        assert_eq!(bytes, entry.content.as_bytes());
        let text = std::str::from_utf8(&bytes).unwrap();
        assert!(!text.contains('\r') && text.ends_with('\n') && !text.ends_with("\n\n"));
        assert!(text.chars().all(|c| (c as u32) < 0x1f300));
        for forbidden in ["gateway", "riela", "addon", "kaiba", "monja"] {
            assert!(
                !text.to_ascii_lowercase().contains(forbidden),
                "{}: {forbidden}",
                entry.name
            );
        }
    }
}
