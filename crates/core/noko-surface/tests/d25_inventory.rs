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
            "--session-store",
            "--artifact-root",
            "--max-steps",
            "--max-concurrency",
            "--max-loop-iterations",
            "--default-timeout-ms",
            "--timeout-ms",
            "--mock-scenario",
            "--entry-step",
            "--resume-session-id",
            "--instance",
            "--workflow-definition-dir",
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
