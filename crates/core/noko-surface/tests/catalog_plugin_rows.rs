use noko_surface::{Availability, Binding, SurfaceKind, catalog};

#[test]
fn dispatched_plugin_commands_are_cataloged() {
    for command in [
        "search",
        "download",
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
        "exec",
        "log",
        "config show",
        "config deny",
        "config allow",
        "config set-sandbox",
        "config set-auto-install",
        "config set-egress",
    ] {
        let path = format!("noko plugin {command}");
        let rows: Vec<_> = catalog().iter().filter(|op| {
            op.bindings.iter().any(|binding| matches!(binding, Binding::Cli { path: actual, .. } if *actual == path))
        }).collect();
        assert_eq!(rows.len(), 1, "{path}");
        assert!(
            rows[0]
                .availability
                .contains(&(SurfaceKind::Cli, Availability::Implemented)),
            "{path}"
        );
    }
}

#[test]
fn new_plugin_bindings_match_parser_options() {
    for (command, extra) in [
        ("search", &[][..]),
        ("download", &["--dry-run"][..]),
        (
            "exec",
            &["--list", "--offline", "--sandbox", "--grant-cwd"][..],
        ),
        ("config show", &[][..]),
        ("config deny", &[][..]),
        ("config allow", &[][..]),
        ("config set-sandbox", &["--release"][..]),
        ("config set-auto-install", &[][..]),
        (
            "config set-egress",
            &["--release", "--clear", "--allow-host"][..],
        ),
    ] {
        let path = format!("noko plugin {command}");
        let expected: Vec<_> = ["--scope", "--working-dir"]
            .into_iter()
            .chain(extra.iter().copied())
            .collect();
        let row = catalog()
            .iter()
            .find(|op| {
                op.bindings
                    .iter()
                    .any(|b| matches!(b, Binding::Cli { path: actual, .. } if *actual == path))
            })
            .expect("row");
        assert!(
            row.bindings
                .iter()
                .any(|b| matches!(b, Binding::Cli { options, .. } if *options == expected))
        );
        for surface in [
            SurfaceKind::GraphQl,
            SurfaceKind::WebApi,
            SurfaceKind::Library,
        ] {
            assert!(row.availability.iter().any(|(kind, availability)| *kind == surface && matches!(availability, Availability::Excluded { reason } if !reason.is_empty())), "{path}: {surface:?}");
        }
    }
}
