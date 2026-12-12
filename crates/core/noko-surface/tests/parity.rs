#![forbid(unsafe_code)]

use noko_surface::{
    Availability, Binding, Operation, SurfaceKind, catalog, check_surface, check_surface_against,
    invariant_violations,
};

const ALL: &[(SurfaceKind, Availability)] = &[
    (SurfaceKind::Cli, Availability::Implemented),
    (
        SurfaceKind::GraphQl,
        Availability::Blocked {
            evidence: "pending",
        },
    ),
    (
        SurfaceKind::WebApi,
        Availability::Excluded {
            reason: "not applicable",
        },
    ),
    (
        SurfaceKind::Library,
        Availability::Blocked {
            evidence: "pending",
        },
    ),
];
const BASE: Operation = Operation {
    id: "one",
    family: "workflow",
    summary: "Run workflow",
    bindings: &[Binding::Cli {
        path: "noko workflow run",
        options: &[],
    }],
    availability: ALL,
};

#[test]
fn catalog_is_valid_and_stable() {
    assert_eq!(catalog(), catalog());
    assert_eq!(invariant_violations(catalog()), vec![]);
    for command in [
        "install",
        "uninstall",
        "update",
        "link",
        "unlink",
        "enable",
        "disable",
        "list",
        "config-dir",
        "action",
        "log",
    ] {
        let expected = format!("noko plugin {command}");
        assert!(
            catalog().iter().any(|op| op.family == "plugin"
                && op.bindings.iter().any(
                    |binding| matches!(binding, Binding::Cli { path, .. } if *path == expected)
                )
                && op
                    .availability
                    .contains(&(SurfaceKind::Cli, Availability::Implemented))),
            "{expected}"
        );
    }
}

#[test]
fn detects_duplicates_and_availability_errors() {
    let duplicate = Operation {
        bindings: &[
            Binding::Cli {
                path: "noko workflow run",
                options: &[],
            },
            Binding::GraphQl {
                root: "Query",
                field: "run",
            },
        ],
        availability: &[(SurfaceKind::GraphQl, Availability::Implemented)],
        ..BASE
    };
    let another = Operation {
        id: "two",
        bindings: &[Binding::GraphQl {
            root: "Query",
            field: "run",
        }],
        availability: &[
            (SurfaceKind::Cli, Availability::Implemented),
            (SurfaceKind::GraphQl, Availability::Blocked { evidence: "" }),
            (SurfaceKind::WebApi, Availability::Excluded { reason: "" }),
        ],
        ..BASE
    };
    let violations = invariant_violations(&[BASE, duplicate, another]);
    for reason in [
        "duplicate operation id",
        "duplicate binding identity",
        "missing availability",
        "implemented surface has no binding",
        "empty evidence or reason",
        "unavailable surface has binding",
    ] {
        assert!(
            violations.iter().any(|v| v.reason == reason),
            "{reason}: {violations:?}"
        );
    }
    assert!(
        violations.iter().any(
            |v| v.surface == Some(SurfaceKind::Cli) && v.reason == "duplicate binding identity"
        )
    );
    assert!(violations.iter().any(
        |v| v.surface == Some(SurfaceKind::GraphQl) && v.reason == "duplicate binding identity"
    ));
}

#[test]
fn rejects_forbidden_text_in_all_fields() {
    for text in [
        "gateway",
        "addon",
        "add-on",
        "kaiba",
        "monja",
        "SwiftDeletionReadiness",
        "SwiftPackagingReadiness",
    ] {
        let op = Operation {
            summary: text,
            ..BASE
        };
        assert!(!invariant_violations(&[op]).is_empty(), "{text}");
    }
    let op = Operation {
        family: "plugin",
        summary: "Apple action",
        ..BASE
    };
    assert!(
        invariant_violations(&[op])
            .iter()
            .any(|v| v.reason.contains("Apple"))
    );
    let op = Operation {
        bindings: &[Binding::Cli {
            path: "noko/apple-read",
            options: &["--gateway"],
        }],
        availability: &[
            (SurfaceKind::Cli, Availability::Implemented),
            (
                SurfaceKind::GraphQl,
                Availability::Blocked { evidence: "addon" },
            ),
            (
                SurfaceKind::WebApi,
                Availability::Excluded { reason: "monja" },
            ),
            (
                SurfaceKind::Library,
                Availability::Blocked {
                    evidence: "pending",
                },
            ),
        ],
        ..BASE
    };
    let violations = invariant_violations(&[op]);
    for text in ["Apple", "gateway", "addon", "monja"] {
        assert!(violations.iter().any(|v| v.reason.contains(text)), "{text}");
    }
}

#[test]
fn surface_comparison_is_an_exact_bijection() {
    assert!(check_surface_against(&[BASE], SurfaceKind::Cli, &["one"]).is_empty());
    let actual = check_surface_against(&[BASE], SurfaceKind::Cli, &["extra", "extra"]);
    assert_eq!(
        actual
            .iter()
            .map(|v| (v.subject.as_str(), v.reason.as_str()))
            .collect::<Vec<_>>(),
        vec![
            ("extra", "duplicate enumerated id"),
            ("extra", "extra or unimplemented id"),
            ("one", "missing implemented id")
        ]
    );
    let ids: Vec<_> = catalog()
        .iter()
        .filter(|op| {
            op.availability
                .contains(&(SurfaceKind::Cli, Availability::Implemented))
        })
        .map(|op| op.id)
        .collect();
    assert!(check_surface(SurfaceKind::Cli, &ids).is_empty());
}

#[test]
fn required_families_are_represented() {
    for family in [
        "workflow",
        "session",
        "loop",
        "plugin",
        "config",
        "events",
        "routine",
        "console",
        "web",
        "work",
        "bot",
        "remote",
        "ask",
        "model",
        "memory",
        "retention",
        "package",
        "observe",
        "specialist",
        "distributed",
    ] {
        assert!(catalog().iter().any(|op| op.family == family), "{family}");
    }
}

fn cli_options(id: &str) -> &'static [&'static str] {
    catalog()
        .iter()
        .find(|op| op.id == id)
        .and_then(|op| {
            op.bindings.iter().find_map(|binding| match binding {
                Binding::Cli { options, .. } => Some(*options),
                _ => None,
            })
        })
        .unwrap_or_else(|| panic!("missing CLI binding for {id}"))
}

#[test]
fn cli_shared_options_match_documented_commands() {
    let inspect = cli_options("workflow.inspect");
    for option in [
        "--scope",
        "--output",
        "--executable",
        "--structure",
        "--host",
        "--strict-host",
        "--working-dir",
    ] {
        assert!(inspect.contains(&option), "workflow.inspect: {option}");
    }
    for command in [
        "install",
        "uninstall",
        "update",
        "link",
        "unlink",
        "enable",
        "disable",
        "list",
        "config-dir",
        "action",
        "log",
    ] {
        let id = format!("plugin.{command}");
        let options = cli_options(&id);
        for option in ["--scope", "--working-dir", "--output"] {
            assert!(options.contains(&option), "{id}: {option}");
        }
    }
    assert!(!cli_options("bot.update").contains(&"--id"));
}

#[test]
fn session_latest_and_workflow_definition_options_are_present() {
    for option in ["--workflow", "--scope", "--output"] {
        assert!(cli_options("session.latest").contains(&option), "{option}");
    }
    let common = ["--output"];
    let mutation = [
        "--actor",
        "--actor-kind",
        "--evidence",
        "--expected-revision",
        "--expected-version",
        "--history-retention",
        "--reason",
        "--dry-run",
        "--yes",
    ];
    let cases: &[(&str, bool, &[&str])] = &[
        ("history", false, &["--limit"]),
        ("show", false, &["--version", "--field", "--authored"]),
        ("diff", false, &["--from", "--to", "--to-source"]),
        ("update", true, &["--patch", "--file", "--from-file"]),
        (
            "update-prompt",
            true,
            &["--node", "--field", "--text", "--text-file"],
        ),
        ("restore", true, &["--version"]),
        ("undo", true, &[]),
        ("redo", true, &[]),
        ("import", true, &["--from-file", "--force"]),
        (
            "export",
            true,
            &["--to", "--file", "--version", "--overwrite"],
        ),
        ("prune", true, &["--keep", "--all-workflows"]),
        ("purge-history", true, &["--all-workflows"]),
    ];
    for &(action, mutating, specific) in cases {
        let id = format!("workflow.definition.{action}");
        let options = cli_options(&id);
        let mut expected = common.to_vec();
        if mutating {
            expected.extend(mutation);
        }
        expected.extend_from_slice(specific);
        assert_eq!(options.len(), expected.len(), "{id}: {options:?}");
        for option in expected {
            assert!(options.contains(&option), "{id}: {option}");
        }
    }
}

#[test]
fn sandbox_run_options_match_command_contract() {
    let operation = catalog()
        .iter()
        .find(|op| op.id == "sandbox.run")
        .expect("sandbox run operation");
    if operation
        .availability
        .iter()
        .any(|(surface, availability)| {
            *surface == SurfaceKind::Cli && matches!(availability, Availability::Blocked { .. })
        })
    {
        assert!(operation.bindings.is_empty());
        return;
    }
    let options = cli_options("sandbox.run");
    for option in [
        "--backend",
        "--options",
        "--working-dir",
        "--read-path",
        "--write-path",
        "--credential-path",
        "--env",
        "--allow-network",
        "--container-image",
        "--timeout-ms",
    ] {
        assert!(options.contains(&option), "{option}");
    }
}

#[test]
fn bot_suggestion_options_are_action_specific() {
    for (action, expected) in [
        ("list", &["--status"][..]),
        ("accept", &["--run", "--mock-scenario"][..]),
        ("dismiss", &["--reason"][..]),
    ] {
        let id = format!("bot.suggestion.{action}");
        let options = cli_options(&id);
        for shared in ["--scope", "--working-dir", "--output"] {
            assert!(options.contains(&shared), "{id}: {shared}");
        }
        for option in ["--status", "--run", "--mock-scenario", "--reason"] {
            assert_eq!(
                options.contains(&option),
                expected.contains(&option),
                "{id}: {option}"
            );
        }
    }
}

#[test]
fn d39_operations_and_options_are_present() {
    let cases: &[(&str, &str, &[&str])] = &[
        ("config.path", "noko config path", &["--output"]),
        (
            "config.show",
            "noko config show",
            &["--effective", "--output"],
        ),
        ("config.init", "noko config init", &["--force", "--output"]),
        ("config.validate", "noko config validate", &["--output"]),
        ("config.set", "noko config set", &["--output"]),
        (
            "workflow.show",
            "noko workflow show",
            &["--compact", "--scope", "--output"],
        ),
        (
            "workflow.import",
            "noko workflow import",
            &["--overwrite", "--output"],
        ),
        (
            "workflow.export",
            "noko workflow export",
            &["--file", "--dir", "--compact", "--scope", "--output"],
        ),
        (
            "package.sync",
            "noko package sync",
            &["--scope", "--output"],
        ),
    ];
    for &(id, path, expected) in cases {
        let op = catalog().iter().find(|op| op.id == id).expect("operation");
        assert!(
            op.availability
                .contains(&(SurfaceKind::Cli, Availability::Implemented)),
            "{id}"
        );
        assert!(op.bindings.iter().any(|binding| matches!(binding, Binding::Cli { path: actual, options } if *actual == path && *options == expected)), "{id}");
    }
    assert_eq!(
        cli_options("workflow.list"),
        &[
            "--source",
            "--package",
            "--scope",
            "--activation",
            "--description",
            "--output"
        ]
    );
    assert_eq!(
        cli_options("workflow.register"),
        &["--id", "--overwrite", "--output"]
    );
    assert!(cli_options("workflow.validate").contains(&"--file"));
    assert!(cli_options("workflow.update").contains(&"--expected-revision"));
}
