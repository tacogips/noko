//! Paired parser checks for command operands with mutually exclusive alternatives.
use super::parse;
use crate::cli::toplevel::TopLevel;

fn check(top: TopLevel, args: &[&str], accepted: bool) {
    let argv: Vec<String> = args.iter().map(|arg| (*arg).to_owned()).collect();
    let result = parse(top, &argv);
    assert_eq!(
        result.is_ok(),
        accepted,
        "{top:?} {args:?}: {}",
        result
            .err()
            .map_or_else(|| "accepted".into(), |e| e.to_string())
    );
}

#[test]
fn conditional_operand_alternatives_are_enforced() {
    use TopLevel::{Board, Gql, Graphql, Knowledge, Mesh, Plugin, Routine, Sandbox, Workflow};
    let cases: &[(TopLevel, &[&str], bool)] = &[
        (Board, &["create", "--title", "x", "--parent", "p"], true),
        (Board, &["create", "--title", "x", "--topic", "t"], true),
        (Board, &["create", "--title", "x"], false),
        (
            Board,
            &["create", "--title", "x", "--parent", "p", "--topic", "t"],
            false,
        ),
        (Board, &["move", "x", "--parent", "p"], true),
        (Board, &["move", "x", "--root"], true),
        (Board, &["move", "x"], false),
        (Board, &["move", "x", "--parent", "p", "--root"], false),
        (Board, &["link", "x", "--drone", "d"], true),
        (Board, &["link", "x", "--note", "n"], true),
        (Board, &["link", "x"], false),
        (Board, &["link", "x", "--drone", "d", "--note", "n"], false),
        (
            Plugin,
            &["config", "set-egress", "--release", "r", "--clear"],
            true,
        ),
        (
            Plugin,
            &[
                "config",
                "set-egress",
                "--release",
                "r",
                "--allow-host",
                "example.invalid",
            ],
            true,
        ),
        (Plugin, &["config", "set-egress", "--release", "r"], false),
        (Plugin, &["exec", "--list"], true),
        (Plugin, &["exec", "command", "--", "arg"], true),
        (Plugin, &["exec"], false),
        (Plugin, &["exec", "--list", "command"], false),
        (
            Plugin,
            &[
                "config",
                "set-egress",
                "--release",
                "r",
                "--clear",
                "--allow-host",
                "example.invalid",
            ],
            false,
        ),
        (
            Mesh,
            &["delegate-policy", "set", "node", "--allow-tags", "work"],
            true,
        ),
        (Mesh, &["delegate-policy", "set", "node"], false),
        (Mesh, &["delegate-policy", "show", "node"], true),
        (Mesh, &["delegate-policy", "show"], false),
        (Sandbox, &["container", "default", "name"], true),
        (Sandbox, &["container", "default", "--clear"], true),
        (
            Sandbox,
            &[
                "container",
                "default",
                "--runtime",
                "docker",
                "--image",
                "image",
            ],
            true,
        ),
        (Sandbox, &["container", "default"], false),
        (Sandbox, &["container", "default", "name", "--clear"], false),
        (
            Routine,
            &[
                "create",
                "--name",
                "x",
                "--task",
                "t",
                "--workflow",
                "w",
                "--every",
                "1h",
            ],
            true,
        ),
        (
            Routine,
            &[
                "create",
                "--name",
                "x",
                "--task",
                "t",
                "--workflow",
                "w",
                "--schedule",
                "0 * * * *",
            ],
            true,
        ),
        (
            Routine,
            &["create", "--name", "x", "--task", "t", "--workflow", "w"],
            false,
        ),
        (
            Routine,
            &[
                "create",
                "--name",
                "x",
                "--task",
                "t",
                "--workflow",
                "w",
                "--every",
                "1h",
                "--schedule",
                "0 * * * *",
            ],
            false,
        ),
        (
            Knowledge,
            &["add", "--library", "l", "--notebook", "n", "--file", "f"],
            true,
        ),
        (
            Knowledge,
            &["add", "--library", "l", "--notebook", "n", "--stdin"],
            true,
        ),
        (
            Knowledge,
            &["add", "--library", "l", "--notebook", "n"],
            false,
        ),
        (
            Knowledge,
            &[
                "add",
                "--library",
                "l",
                "--notebook",
                "n",
                "--file",
                "f",
                "--stdin",
            ],
            false,
        ),
        (
            Knowledge,
            &["update", "id", "--expected-revision", "1", "--file", "f"],
            true,
        ),
        (
            Knowledge,
            &["update", "id", "--expected-revision", "1", "--stdin"],
            true,
        ),
        (
            Knowledge,
            &["update", "id", "--expected-revision", "1"],
            false,
        ),
        (
            Knowledge,
            &[
                "update",
                "id",
                "--expected-revision",
                "1",
                "--file",
                "f",
                "--stdin",
            ],
            false,
        ),
        (Workflow, &["definition", "prune", "w"], true),
        (Workflow, &["definition", "prune", "--all-workflows"], true),
        (Workflow, &["definition", "prune"], false),
        (
            Workflow,
            &["definition", "prune", "w", "--all-workflows"],
            false,
        ),
        (Workflow, &["definition", "purge-history", "w"], true),
        (
            Workflow,
            &["definition", "purge-history", "--all-workflows"],
            true,
        ),
        (Workflow, &["definition", "purge-history"], false),
        (
            Workflow,
            &["definition", "purge-history", "w", "--all-workflows"],
            false,
        ),
    ];
    for &(top, args, accepted) in cases {
        check(top, args, accepted);
    }
    for top in [Graphql, Gql] {
        for action in ["execute", "document"] {
            for source in ["--query", "--document", "--query-file", "--document-file"] {
                check(top, &[action, source, "value"], true);
            }
            check(top, &[action], false);
            check(top, &[action, "--query", "x", "--document", "y"], false);
        }
        for action in [
            "replay-communication",
            "retry-communication",
            "retry-communication-delivery",
        ] {
            let base = [action, "--workflow", "w", "--execution", "e"];
            check(
                top,
                &[base[0], base[1], base[2], base[3], base[4], "c"],
                true,
            );
            check(
                top,
                &[
                    base[0],
                    base[1],
                    base[2],
                    base[3],
                    base[4],
                    "--communication-id",
                    "c",
                ],
                true,
            );
            check(top, &base, false);
            check(
                top,
                &[
                    base[0],
                    base[1],
                    base[2],
                    base[3],
                    base[4],
                    "c",
                    "--communication-id",
                    "c",
                ],
                false,
            );
        }
        check(
            top,
            &[
                "send-manager-message",
                "--workflow",
                "w",
                "--execution",
                "e",
                "--message",
                "m",
            ],
            true,
        );
        check(
            top,
            &[
                "send-manager-message",
                "--workflow",
                "w",
                "--execution",
                "e",
                "--message-file",
                "f",
            ],
            true,
        );
        check(
            top,
            &[
                "send-manager-message",
                "--workflow",
                "w",
                "--execution",
                "e",
            ],
            false,
        );
        check(
            top,
            &[
                "send-manager-message",
                "--workflow",
                "w",
                "--execution",
                "e",
                "--message",
                "m",
                "--message-file",
                "f",
            ],
            false,
        );
    }
}
