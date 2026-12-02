use std::collections::{BTreeMap, BTreeSet};

use noko_graphql::{
    AllRootScopePolicy, Domain, HostSurfaceProfile, RootAuthorizationError, RootKind, Scope,
    ScopePolicy, authorize_roots, config_mutation_fields, required_scope, root_field, root_fields,
};
use noko_surface::Binding;

const LEAN_POLICY: &str =
    include_str!("../../../../formal/NokoSpec/Services/ServerAuthSandbox.lean");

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
    assert_eq!(root_fields().len(), 63);
    assert_eq!(inventory.len(), root_fields().len());
    assert_eq!(inventory, formal);

    let counts = [
        (Query, Read, 19),
        (Query, Admin, 0),
        (Mutation, Operate, 30),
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
    let inventory: BTreeSet<_> = root_fields()
        .iter()
        .map(|field| (field.kind, field.name))
        .collect();
    let excluded = [
        (RootKind::Mutation, "createWorkflowInstance"),
        (RootKind::Mutation, "deleteWorkflowInstance"),
        (RootKind::Mutation, "replayCommunication"),
        (RootKind::Mutation, "retryCommunicationDelivery"),
        (RootKind::Mutation, "sendManagerMessage"),
        (RootKind::Mutation, "updateWorkflowInstance"),
        (RootKind::Query, "loopEvidence"),
        (RootKind::Query, "loopEvidenceDiff"),
        (RootKind::Query, "loopSessions"),
        (RootKind::Query, "loopWorkflowStats"),
        (RootKind::Query, "managerSession"),
        (RootKind::Query, "sessionHealth"),
        (RootKind::Query, "sessionProgress"),
        (RootKind::Query, "workflowInstance"),
        (RootKind::Query, "workflowInstances"),
        (RootKind::Query, "workflowSession"),
        (RootKind::Query, "workflowSessions"),
    ];
    let new_plugins = [
        (RootKind::Query, "plugin"),
        (RootKind::Query, "plugins"),
        (RootKind::Mutation, "enablePlugin"),
        (RootKind::Mutation, "disablePlugin"),
        (RootKind::Mutation, "runPluginAction"),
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
        BTreeSet::from(new_plugins)
    );
    for (kind, name) in excluded {
        assert_eq!(required_scope(kind, name), None);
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
        (ServeMachine, &[Console, Configuration], 15, 34),
        (ServeBrowser, &[Routine], 17, 39),
        (CliLibrary, &[Console, Configuration], 18, 34),
        (NokoApp, &[TaskHandover], 17, 39),
    ];
    for (profile, omitted, queries, mutations) in expectations {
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
            let expected = (profile == CliLibrary).then_some(Scope::Read);
            assert_eq!(profile.required_scope(RootKind::Query, name), expected);
            assert_eq!(
                profile
                    .roots()
                    .any(|root| root.kind == RootKind::Query && root.name == name),
                profile == CliLibrary,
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
