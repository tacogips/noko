use noko_surface::{Availability, Binding, SurfaceKind, catalog};

#[test]
fn shipped_control_commands_have_catalog_bindings() {
    for id in [
        "serve.before-snapshot",
        "graphql.manager-session",
        "graphql.send-manager-message",
        "graphql.replay-communication",
        "graphql.retry-communication-delivery",
        "graphql.retry-communication",
    ] {
        let op = catalog()
            .iter()
            .find(|op| op.id == id)
            .expect("catalog row");
        assert!(
            op.availability
                .contains(&(SurfaceKind::Cli, Availability::Implemented)),
            "{id}"
        );
        assert!(
            op.bindings
                .iter()
                .any(|binding| matches!(binding, Binding::Cli { .. })),
            "{id}"
        );
    }
}

#[test]
fn instance_and_environment_commands_expose_server() {
    for op in catalog()
        .iter()
        .filter(|op| matches!(op.family, "instance" | "environment"))
    {
        assert!(op.bindings.iter().any(|binding| matches!(binding, Binding::Cli { options, .. } if options.contains(&"--server"))), "{}", op.id);
    }
}

#[test]
fn workflow_versions_lists_paging_options() {
    let op = catalog()
        .iter()
        .find(|op| op.id == "workflow.versions")
        .expect("catalog row");
    assert!(op.bindings.iter().any(|binding| matches!(binding, Binding::Cli { options, .. } if options.contains(&"--before-snapshot") && options.contains(&"--limit"))));
}
