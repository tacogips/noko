use super::IsolatedNokoEnv;

#[test]
fn workflow_definition_prompt_updates() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let source = root.join("source");
    std::fs::create_dir_all(source.join("nodes")).unwrap();
    std::fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodeRegistry":[{"id":"run","nodeFile":"nodes/run.json"}]}"#,
    )
    .unwrap();
    std::fs::write(
        source.join("nodes/run.json"),
        r#"{"nodeType":"agent","promptTemplate":"old"}"#,
    )
    .unwrap();
    let run = |args: &[&str]| {
        let output = env
            .command()
            .args(args)
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    run(&["workflow", "register", source.to_str().unwrap()]);
    run(&[
        "workflow",
        "definition",
        "update-prompt",
        "fixture",
        "--text",
        "first",
    ]);
    run(&[
        "workflow",
        "definition",
        "update-prompt",
        "fixture",
        "--node",
        "run",
        "--field",
        "promptTemplate",
        "--text",
        "second",
    ]);
    let output = run(&[
        "workflow",
        "definition",
        "show",
        "fixture",
        "--output",
        "json",
    ]);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(result.to_string().contains("second"));
    let rejected = env
        .command()
        .args([
            "workflow",
            "definition",
            "update-prompt",
            "fixture",
            "--node",
            "run",
            "--field",
            "unknown",
            "--text",
            "bad",
        ])
        .current_dir(&root)
        .output()
        .unwrap();
    assert!(!rejected.status.success());
    let output = run(&[
        "workflow",
        "definition",
        "show",
        "fixture",
        "--output",
        "json",
    ]);
    let persisted: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(persisted.to_string().contains("second"));
    assert!(!persisted.to_string().contains("bad"));
}

#[test]
fn workflow_definition_edit_resolves_catalog_parent() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let run = |args: &[&str]| {
        let output = env
            .command()
            .args(args)
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    for (name, json) in [
        (
            "base",
            r#"{"id":"base","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
        ),
        ("child", r#"{"id":"child","extends":"base"}"#),
    ] {
        let source = root.join(name);
        std::fs::create_dir(&source).unwrap();
        std::fs::write(source.join("workflow.json"), json).unwrap();
        run(&["workflow", "register", source.to_str().unwrap()]);
    }
    run(&[
        "workflow",
        "definition",
        "update",
        "child",
        "--patch",
        r#"[{"op":"add","path":"/workflow.json/description","value":"edited"}]"#,
    ]);
    let show = run(&[
        "workflow",
        "definition",
        "show",
        "child",
        "--output",
        "json",
    ]);
    let value: serde_json::Value = serde_json::from_slice(&show.stdout).unwrap();
    assert_eq!(value["runtime"]["workflow"]["description"], "edited");
}

#[test]
fn definition_rejects_unbound_catalog_options_and_invalid_all_workflows() {
    use noko_surface::{Binding, catalog};
    let definitions: Vec<_> = catalog()
        .iter()
        .flat_map(|operation| operation.bindings.iter())
        .filter_map(|binding| {
            if let Binding::Cli { path, options } = binding
                && path.starts_with("noko workflow definition ")
            {
                Some((*path, *options))
            } else {
                None
            }
        })
        .collect();
    for (path, expected) in [
        (
            "noko workflow definition history",
            &["--output", "--limit"][..],
        ),
        (
            "noko workflow definition show",
            &["--output", "--version", "--field", "--authored"][..],
        ),
        (
            "noko workflow definition diff",
            &["--output", "--from", "--to", "--to-source"][..],
        ),
    ] {
        let (_, bound) = definitions
            .iter()
            .find(|(candidate, _)| *candidate == path)
            .unwrap();
        assert_eq!(*bound, expected, "{path}");
    }
    let options: std::collections::BTreeSet<_> = definitions
        .iter()
        .flat_map(|(_, options)| options.iter().copied())
        .collect();
    let env = IsolatedNokoEnv::new();
    for (path, bound) in definitions {
        for option in options.iter().filter(|option| !bound.contains(option)) {
            let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
            args.push("fixture");
            args.push(option);
            if !super::boolean_option(option) {
                args.push(super::value(option));
            }
            let output = env
                .command()
                .args(&args)
                .current_dir(env.root())
                .output()
                .unwrap();
            assert_eq!(
                output.status.code(),
                Some(2),
                "{args:?}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(
                String::from_utf8_lossy(&output.stderr).contains("not applicable"),
                "{args:?}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
    }
    for (args, diagnostic) in [
        (
            vec![
                "workflow",
                "definition",
                "prune",
                "fixture",
                "--all-workflows",
            ],
            "--all-workflows cannot be combined",
        ),
        (
            vec![
                "workflow",
                "definition",
                "purge-history",
                "--all-workflows",
                "--workflow-definition-dir",
                ".",
            ],
            "--workflow-definition-dir",
        ),
    ] {
        let output = env
            .command()
            .args(&args)
            .current_dir(env.root())
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

#[test]
fn definition_update_resolves_shared_node() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let run = |args: &[&str]| {
        let output = env
            .command()
            .args(args)
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output
    };
    for (name, json) in [
        (
            "shared",
            r#"{"id":"shared","nodeRegistry":[{"id":"run","nodeFile":"run.json"}],"steps":[{"id":"run","nodeId":"run"}]}"#,
        ),
        (
            "consumer",
            r#"{"id":"consumer","nodeRegistry":[{"id":"local","nodeRef":{"workflowId":"shared","nodeId":"run"}}],"steps":[{"id":"local","nodeId":"local"}]}"#,
        ),
    ] {
        let source = root.join(name);
        std::fs::create_dir(&source).unwrap();
        std::fs::write(source.join("workflow.json"), json).unwrap();
        if name == "shared" {
            std::fs::write(
                source.join("run.json"),
                r#"{"nodeType":"agent","promptTemplate":"shared prompt"}"#,
            )
            .unwrap();
        }
        run(&["workflow", "register", source.to_str().unwrap()]);
    }
    run(&[
        "workflow",
        "definition",
        "update",
        "consumer",
        "--patch",
        r#"[{"op":"add","path":"/workflow.json/description","value":"edited"}]"#,
    ]);
    let show = run(&[
        "workflow",
        "definition",
        "show",
        "consumer",
        "--output",
        "json",
    ]);
    let value: serde_json::Value = serde_json::from_slice(&show.stdout).unwrap();
    assert_eq!(value["runtime"]["workflow"]["description"], "edited");
    assert!(value.to_string().contains("shared prompt"));
}
