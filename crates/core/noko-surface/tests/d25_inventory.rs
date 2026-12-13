#![forbid(unsafe_code)]

use noko_surface::{
    Availability, Binding, SurfaceKind, catalog, check_surface, invariant_violations,
};

fn cli_binding(op: &noko_surface::Operation) -> Option<(&'static str, &'static [&'static str])> {
    op.bindings.iter().find_map(|binding| match binding {
        Binding::Cli { path, options } => Some((*path, *options)),
        _ => None,
    })
}

#[test]
fn retired_cli_rows_excluded() {
    let mut count = 0;
    for op in catalog() {
        if let Some((path, _)) = cli_binding(op)
            && [
                "noko ask",
                "noko remote",
                "noko bot",
                "noko worker",
                "noko serve pairing",
            ]
            .iter()
            .any(|prefix| {
                path == *prefix
                    || path
                        .strip_prefix(prefix)
                        .is_some_and(|tail| tail.starts_with(' '))
            })
        {
            count += 1;
            assert!(
                op.availability.contains(&(
                    SurfaceKind::Cli,
                    Availability::Excluded {
                        reason: "Retired by D25"
                    }
                )),
                "{path}"
            );
        }
    }
    assert!(count > 0);
}

#[test]
fn no_remote_or_bot_options_remain() {
    for op in catalog() {
        if let Some((path, options)) = cli_binding(op) {
            assert!(
                !options.contains(&"--remote") && !options.contains(&"--bot"),
                "{path}"
            );
            if path == "noko loop start" {
                for flag in ["--endpoint", "--auth-token", "--auth-token-env"] {
                    assert!(!options.contains(&flag), "{path}: {flag}");
                }
            }
        }
    }
}

#[test]
fn run_direct_row_present() {
    let op = catalog()
        .iter()
        .find(|op| op.id == "run.direct")
        .expect("run.direct");
    let (path, options) = cli_binding(op).expect("CLI binding");
    assert_eq!(path, "noko run");
    assert!(
        op.availability
            .contains(&(SurfaceKind::Cli, Availability::Implemented))
    );
    assert_eq!(
        options,
        &[
            "--var",
            "--variables",
            "--variables-file",
            "--working-dir",
            "--output",
            "--max-steps",
            "--max-concurrency",
            "--max-loop-iterations",
            "--default-timeout-ms",
            "--timeout-ms",
            "--mock-scenario",
            "--entry-step",
            "--resume-session-id",
            "--instance",
            "--stall-recovery",
            "--no-stall-recovery",
            "--stall-check-interval-seconds",
            "--stall-threshold-seconds",
            "--stall-nudge-grace-seconds",
            "--stall-strategy",
            "--stall-nudge-prompt",
            "--stall-max-nudges",
            "--stall-max-handover-restarts"
        ]
    );
}

#[test]
fn sandbox_container_rows_present() {
    for (action, expected) in [
        ("list", &["--output"][..]),
        (
            "register",
            &["--runtime", "--image", "--runner-path", "--replace"][..],
        ),
        ("remove", &["--force"][..]),
        (
            "default",
            &["--runtime", "--image", "--runner-path", "--clear"][..],
        ),
        ("show", &["--default", "--resolve", "--output"][..]),
    ] {
        let path = format!("noko sandbox container {action}");
        let op = catalog()
            .iter()
            .find(|op| cli_binding(op).is_some_and(|(p, _)| p == path))
            .expect("container row");
        assert!(
            op.availability
                .contains(&(SurfaceKind::Cli, Availability::Implemented))
        );
        assert_eq!(cli_binding(op).expect("CLI binding").1, expected);
    }
}

#[test]
fn check_surface_has_no_violations() {
    assert_eq!(invariant_violations(catalog()), vec![]);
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
fn extension_rows_present() {
    let expected: &[(&str, &[&str])] = &[
        (
            "send",
            &[
                "--topic",
                "--detach",
                "--local",
                "--node",
                "--workflow",
                "--after",
                "--working-dir",
                "--output",
            ],
        ),
        ("research", &["--topic", "--thread", "--output"]),
        ("research ask", &["--topic", "--thread", "--output"]),
        ("research show", &["--output"]),
        ("research close", &[]),
        ("research promote", &["--title"]),
        ("topic list", &[]),
        ("topic show", &[]),
        (
            "topic create",
            &[
                "--repo",
                "--project",
                "--allow-delegate-tag",
                "--allow-node",
                "--local-only",
                "--sync-mode",
                "--preferred-workflow",
            ],
        ),
        (
            "topic set-policy",
            &[
                "--allow-delegate-tag",
                "--allow-node",
                "--local-only",
                "--sync-mode",
                "--preferred-workflow",
            ],
        ),
        ("drone list", &["--topic", "--status", "--output"]),
        (
            "drone status",
            &["--follow", "--output", "--export-workflow"],
        ),
        ("drone answer", &["--request", "--option", "--text"]),
        ("drone cancel", &[]),
        ("drone approve", &["--reject"]),
        (
            "mesh init",
            &[
                "--env-id",
                "--role",
                "--listen",
                "--tailscale-socket",
                "--reset",
            ],
        ),
        ("mesh peer add", &["--peer-id", "--role", "--addr"]),
        ("mesh peer remove", &[]),
        ("mesh peer list", &[]),
        ("mesh serve", &[]),
        ("mesh nodes", &["--output"]),
        ("mesh telemetry", &["--output"]),
        ("mesh delegate-policy set", &["--allow-tags"]),
        ("mesh delegate-policy show", &[]),
        (
            "board list",
            &["--parent", "--topic", "--status", "--output"],
        ),
        ("board show", &["--output"]),
        (
            "board create",
            &["--title", "--parent", "--topic", "--kind", "--status"],
        ),
        ("board move", &["--parent", "--root"]),
        ("board locate", &["--parent"]),
        ("board unlocate", &["--parent"]),
        ("board status", &["--expected-revision"]),
        ("board comment", &["--body", "--reply-to"]),
        ("board promote", &[]),
        ("board link", &["--drone", "--note"]),
        ("board view", &["--output"]),
        (
            "knowledge add",
            &[
                "--library",
                "--notebook",
                "--file",
                "--stdin",
                "--topic",
                "--tag",
            ],
        ),
        ("knowledge show", &["--output"]),
        (
            "knowledge list",
            &[
                "--library",
                "--notebook",
                "--topic",
                "--category",
                "--output",
            ],
        ),
        (
            "knowledge search",
            &["--topic", "--class", "--limit", "--output"],
        ),
        ("knowledge link", &[]),
        ("knowledge attach", &["--file", "--media-type"]),
        (
            "knowledge update",
            &["--file", "--stdin", "--expected-revision"],
        ),
        (
            "search",
            &[
                "--scope",
                "--topic",
                "--class",
                "--limit",
                "--jev-filter",
                "--jev-threshold",
                "--jev-mode",
                "--output",
            ],
        ),
        ("search index", &["--output"]),
        ("search reindex", &["--allow-omitted-sources", "--output"]),
        ("search status", &["--output"]),
    ];
    for (suffix, options) in expected {
        let path = format!("noko {suffix}");
        let op = catalog()
            .iter()
            .find(|op| cli_binding(op).is_some_and(|(p, _)| p == path))
            .expect("extension row");
        assert!(
            op.availability
                .contains(&(SurfaceKind::Cli, Availability::Implemented)),
            "{path}"
        );
        assert_eq!(cli_binding(op).expect("CLI binding").1, *options, "{path}");
    }
}

#[test]
fn extension_rows_have_no_remote_or_bot() {
    let families = [
        "send",
        "research",
        "topic",
        "drone",
        "mesh",
        "board",
        "knowledge",
        "search",
    ];
    for op in catalog().iter().filter(|op| families.contains(&op.family)) {
        if let Some((path, options)) = cli_binding(op) {
            assert!(
                !options.contains(&"--remote") && !options.contains(&"--bot"),
                "{path}"
            );
        }
    }
}

#[test]
fn d39_retired_options_are_absent_from_every_cli_binding() {
    let retired = [
        "--session-store",
        "--artifact-root",
        "--workflow-definition-dir",
        "--event-root",
        "--runtime-environment-file",
        "--from-registry",
        "--mutable",
        "--exclude-mutable",
    ];
    for op in catalog() {
        for binding in op.bindings {
            if let Binding::Cli { path, options } = binding {
                for flag in retired {
                    assert!(!options.contains(&flag), "{path}: {flag}");
                }
            }
        }
    }
}
