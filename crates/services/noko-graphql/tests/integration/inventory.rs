use std::collections::{BTreeMap, BTreeSet};

use noko_graphql::{
    AllRootScopePolicy, Domain, HostSurfaceProfile, RootAuthorizationError, RootKind, Scope,
    ScopePolicy, authorize_roots, config_mutation_fields, required_scope, root_field, root_fields,
};
use noko_surface::Binding;

const LEAN_POLICY: &str =
    include_str!("../../../../../formal/NokoSpec/Services/ServerAuthSandbox.lean");

fn lean_fields(definition: &str) -> impl Iterator<Item = &'static str> {
    let prefix = format!("def {definition} : List String := [");
    LEAN_POLICY
        .split_once(&prefix)
        .unwrap()
        .1
        .split_once(']')
        .unwrap()
        .0
        .split('"')
        .skip(1)
        .step_by(2)
}

fn root(kind: &str) -> RootKind {
    match kind {
        "query" => RootKind::Query,
        "mutation" => RootKind::Mutation,
        _ => panic!("unknown catalog root kind"),
    }
}

#[test]
fn inventory_and_scope_match_the_formal_table_bijectively() {
    use RootKind::*;
    use Scope::*;

    let mut formal = BTreeMap::new();
    for (kind, scope, fields) in [
        (Query, Read, lean_fields("readQueries").collect::<Vec<_>>()),
        (
            Mutation,
            Operate,
            lean_fields("operateMutations").collect::<Vec<_>>(),
        ),
        (
            Mutation,
            Admin,
            lean_fields("adminMutations").collect::<Vec<_>>(),
        ),
    ] {
        for field in fields {
            assert!(formal.insert((kind, field), scope).is_none());
        }
    }

    let inventory: BTreeMap<_, _> = root_fields()
        .iter()
        .map(|field| ((field.kind, field.name), field.scope))
        .collect();
    assert_eq!(root_fields().len(), 76);
    assert_eq!(inventory.len(), root_fields().len());
    assert!(
        formal
            .iter()
            .all(|(field, scope)| inventory.get(field) == Some(scope))
    );

    let additions = [
        (Query, "loopEvidence", Read),
        (Query, "loopSessions", Read),
        (Query, "loopWorkflowStats", Read),
        (Query, "loopEvidenceDiff", Read),
        (Query, "workflowSessions", Read),
        (Query, "workflowSession", Read),
        (Query, "sessionProgress", Read),
        (Query, "sessionHealth", Read),
        (Query, "workflowInstances", Read),
        (Query, "workflowInstance", Read),
        (Mutation, "createWorkflowInstance", Operate),
        (Mutation, "updateWorkflowInstance", Operate),
        (Mutation, "deleteWorkflowInstance", Operate),
    ]
    .into_iter()
    .map(|(kind, name, scope)| ((kind, name), scope))
    .collect::<BTreeMap<_, _>>();
    assert_eq!(
        inventory
            .iter()
            .filter(|(key, _)| !formal.contains_key(key))
            .map(|(key, value)| (*key, *value))
            .collect::<BTreeMap<_, _>>(),
        additions
    );

    let counts = [
        (Query, Read, 29),
        (Query, Admin, 0),
        (Mutation, Operate, 33),
        (Mutation, Admin, 14),
    ];
    for (kind, scope, expected) in counts {
        assert_eq!(
            root_fields()
                .iter()
                .filter(|field| field.kind == kind && field.scope == scope)
                .count(),
            expected
        );
    }
    assert_eq!(config_mutation_fields().count(), 10);
    for field in config_mutation_fields() {
        assert_eq!(required_scope(Mutation, field), Some(Admin));
    }
}

#[test]
fn published_inventory_matches_the_current_catalog_with_planned_differences() {
    let catalog: BTreeSet<_> = noko_surface::catalog()
        .iter()
        .flat_map(|operation| operation.bindings)
        .filter_map(|binding| match binding {
            Binding::GraphQl { root: kind, field } => Some((root(kind), *field)),
            _ => None,
        })
        .collect();
    let inventory: BTreeSet<_> = HostSurfaceProfile::ServeMachine
        .roots()
        .chain(HostSurfaceProfile::ServeBrowser.roots())
        .chain(HostSurfaceProfile::NokoApp.roots())
        .map(|field| (field.kind, field.name))
        .collect();
    let excluded: [(RootKind, &str); 0] = [];
    let new_plugins = [
        (RootKind::Query, "plugin"),
        (RootKind::Query, "plugins"),
        (RootKind::Mutation, "enablePlugin"),
        (RootKind::Mutation, "disablePlugin"),
        (RootKind::Mutation, "runPluginAction"),
    ];
    // Operator controls are host-only additions, not entries in the legacy catalog.
    let operator = [
        (RootKind::Query, "environmentStatus"),
        (RootKind::Query, "instanceExecutions"),
        (RootKind::Mutation, "environmentReload"),
        (RootKind::Mutation, "instanceCancel"),
        (RootKind::Mutation, "instanceReload"),
        (RootKind::Mutation, "instanceRun"),
    ];
    assert_eq!(
        catalog
            .difference(&inventory)
            .copied()
            .collect::<BTreeSet<_>>(),
        BTreeSet::from(excluded)
    );
    assert_eq!(
        inventory
            .difference(&catalog)
            .copied()
            .collect::<BTreeSet<_>>(),
        new_plugins
            .into_iter()
            .chain(operator)
            .collect::<BTreeSet<_>>()
    );
    for (kind, name) in excluded {
        assert_eq!(required_scope(kind, name), None);
    }
    for (kind, name) in operator {
        assert_eq!(
            HostSurfaceProfile::ServeBrowser.required_scope(kind, name),
            Some(Scope::Operate)
        );
    }
    for (kind, name) in new_plugins {
        assert_eq!(root_field(kind, name).unwrap().domain, Domain::Plugins);
    }
}

#[test]
fn profiles_mount_exact_domain_and_scope_boundaries() {
    use Domain::*;
    use HostSurfaceProfile::*;

    let expectations: [(HostSurfaceProfile, &[Domain], usize, usize); 4] = [
        (ServeMachine, &[Console, Configuration], 26, 40),
        (ServeBrowser, &[Routine], 30, 49),
        (CliLibrary, &[Console, Configuration], 26, 40),
        (NokoApp, &[TaskHandover], 28, 45),
    ];
    for (profile, omitted, queries, mutations) in expectations {
        assert_eq!(
            profile.required_scope(RootKind::Query, "managerSession"),
            Some(Scope::Read)
        );
        for name in [
            "sendManagerMessage",
            "replayCommunication",
            "retryCommunicationDelivery",
        ] {
            assert_eq!(
                profile.required_scope(RootKind::Mutation, name),
                Some(Scope::Operate)
            );
        }
        assert_eq!(
            profile
                .roots()
                .filter(|item| item.kind == RootKind::Query)
                .count(),
            queries
        );
        assert_eq!(
            profile
                .roots()
                .filter(|item| item.kind == RootKind::Mutation)
                .count(),
            mutations
        );
        for name in ["workflowSession", "sessionHealth", "sessionProgress"] {
            let expected = Some(Scope::Read);
            assert_eq!(profile.required_scope(RootKind::Query, name), expected);
            assert!(
                profile
                    .roots()
                    .any(|root| root.kind == RootKind::Query && root.name == name),
                "{profile:?} {name}"
            );
            assert_eq!(
                profile.root(RootKind::Query, name).map(|root| root.scope),
                expected
            );
        }
        for field in root_fields() {
            let scope = (!omitted.contains(&field.domain)).then_some(field.scope);
            assert_eq!(profile.required_scope(field.kind, field.name), scope);
        }
        assert_eq!(
            profile.required_scope(RootKind::Mutation, "resumeSession"),
            Some(Scope::Operate)
        );
        assert_eq!(
            profile.required_scope(RootKind::Mutation, "enablePlugin"),
            Some(Scope::Admin)
        );
    }
}

#[test]
fn every_resolved_root_must_be_known_visible_and_within_caller_scope() {
    use RootKind::*;
    use Scope::*;

    let policy = AllRootScopePolicy;
    for root in root_fields() {
        for granted in [Read, Operate, Admin] {
            let allowed = match granted {
                Read => root.scope == Read,
                Operate => root.scope != Admin,
                Admin => true,
            };
            assert_eq!(
                authorize_roots([(root.kind, root.name)], granted, &policy).is_ok(),
                allowed
            );
        }
    }

    for roots in [
        [(Query, "workflows"), (Query, "pairingGrants")],
        [(Query, "workflows"), (Query, "remotes")],
        [(Query, "workflows"), (Mutation, "runPluginAction")],
        [(Query, "workflows"), (Mutation, "unknown")],
        [(Query, "workflows"), (Query, "enablePlugin")],
        [(Query, "workflows"), (Query, "__other")],
    ] {
        assert_eq!(
            authorize_roots(roots, Read, &policy),
            Err(RootAuthorizationError)
        );
    }
    assert_eq!(
        authorize_roots([(Query, "unpublished")], Admin, &policy),
        Err(RootAuthorizationError)
    );
    assert_eq!(
        authorize_roots(
            [(Query, "configuration")],
            Admin,
            &HostSurfaceProfile::ServeMachine
        ),
        Err(RootAuthorizationError)
    );
    for kind in [Query, Mutation] {
        for field in ["__type", "__schema", "__typename"] {
            assert_eq!(required_scope(kind, field), Some(Read));
        }
    }
    assert!(
        authorize_roots(
            [
                (Query, "__schema"),
                (Query, "workflows"),
                (Mutation, "runPluginAction")
            ],
            Operate,
            &HostSurfaceProfile::CliLibrary
        )
        .is_ok()
    );
}
