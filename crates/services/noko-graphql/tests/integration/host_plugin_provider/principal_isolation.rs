//! A plugin principal is authorized by its own grants and nothing else.

use std::time::{Duration, Instant};

use noko_graphql::{GraphqlError, plugin::PluginPrincipal, root_fields, routine::RoutinePrincipal};
use noko_plugin::{auth::AuthenticatedPluginInvocation, invocation::InvocationLease};

use super::*;

const PRIVILEGED_MANIFEST: &str = r#"
id = "fixture"
name = "Privileged Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
host_scopes = ["plugin:read", "plugin:run", "owner:control", "admin"]
"#;
const READ: &str = r#"{ plugin(id:"fixture") { id enabled } }"#;

fn invocation(scopes: &[&str]) -> (InvocationLease, AuthenticatedPluginInvocation) {
    let registry = PluginInvocationRegistry::new();
    let now = Instant::now();
    let manifest = PluginManifest::parse(PRIVILEGED_MANIFEST).unwrap();
    let lease = registry
        .issue(
            InvocationRegistration {
                entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Action("run"))
                    .unwrap(),
                workflow_session_id: None,
                caller_ceiling: ScopeSet::new(scopes.iter().copied()).unwrap(),
                confinement_established: true,
                expires_at: now + Duration::from_secs(60),
            },
            now,
        )
        .unwrap();
    let authenticated = registry
        .authenticate_plugin_socket(Some(lease.token().expose_secret()), now)
        .unwrap();
    (lease, authenticated)
}

async fn run(
    schema: &GraphqlSchema,
    caller: &AuthenticatedPluginInvocation,
    document: &str,
) -> Result<async_graphql::Response, GraphqlError> {
    schema
        .execute_as(
            document.len(),
            Request::new(document),
            GraphqlPrincipal::Plugin(caller.clone()),
        )
        .await
}

#[tokio::test]
async fn every_grant_still_reaches_no_host_root_or_subscription() {
    let fixture = Fixture::new();
    // Even a plugin granted scopes with owner-like names gets no host scope.
    let (_lease, caller) = invocation(&["plugin:read", "plugin:run", "owner:control", "admin"]);
    for profile in [
        HostSurfaceProfile::ServeMachine,
        HostSurfaceProfile::ServeBrowser,
        HostSurfaceProfile::CliLibrary,
        HostSurfaceProfile::NokoApp,
    ] {
        let schema = schema(&fixture, profile);
        let allowed = run(&schema, &caller, READ).await.unwrap();
        assert!(allowed.errors.is_empty(), "{:?}", allowed.errors);
        assert_eq!(allowed.data.into_json().unwrap()["plugin"]["id"], "fixture");

        let mut denied: Vec<String> = root_fields()
            .iter()
            .filter(|field| !matches!(field.name, "plugin" | "runPluginAction"))
            .map(|field| {
                let operation = match field.kind {
                    RootKind::Query => "query",
                    RootKind::Mutation => "mutation",
                };
                format!("{operation} {{ {}(id:\"fixture\") }}", field.name)
            })
            .collect();
        denied.extend(
            [
                r#"subscription { plugin(id:"fixture") { id } }"#,
                "subscription { workflows }",
                "{ __typename }",
                r#"mutation { plugin(id:"fixture") { id } }"#,
                r#"query { runPluginAction(id:"fixture") { accepted } }"#,
                r#"{ plugin(id:"fixture") { id } workflows { workflows { workflowId } } }"#,
            ]
            .map(str::to_owned),
        );
        for document in denied {
            assert!(
                matches!(
                    run(&schema, &caller, &document).await,
                    Err(GraphqlError::ScopeInsufficient)
                ),
                "{profile:?} admitted {document}"
            );
        }
    }
    assert!(
        fixture
            .store
            .read()
            .unwrap()
            .records()
            .next()
            .unwrap()
            .enabled()
    );
    assert!(!fixture.root.join("launched").exists());
}

#[tokio::test]
async fn host_only_adapters_refuse_plugin_principals_and_mismatched_routine_scopes() {
    let fixture = Fixture::new();
    let schema = schema(&fixture, HostSurfaceProfile::ServeMachine);
    // The grant would admit this document through `execute_as`.
    let (_lease, caller) = invocation(&["plugin:read"]);
    let routine = |scope| RoutinePrincipal {
        scope,
        machine: false,
        authenticated: true,
    };
    for (plugin_principal, routine_scope, admitted) in [
        (PluginPrincipal::Host, Scope::Admin, true),
        (PluginPrincipal::Invocation(caller), Scope::Admin, false),
        (PluginPrincipal::Host, Scope::Read, false),
    ] {
        let as_routine = schema
            .execute_as_routine(
                READ.len(),
                Request::new(READ),
                Scope::Admin,
                principal(),
                plugin_principal.clone(),
                routine(routine_scope),
            )
            .await;
        let with_authentication = schema
            .execute_authenticated(
                READ.len(),
                Request::new(READ),
                Scope::Admin,
                principal(),
                plugin_principal,
                routine(routine_scope),
                true,
            )
            .await;
        for result in [as_routine, with_authentication] {
            if admitted {
                let response = result.unwrap();
                assert!(response.errors.is_empty(), "{:?}", response.errors);
                assert_eq!(
                    response.data.into_json().unwrap()["plugin"]["id"],
                    "fixture"
                );
            } else {
                assert!(matches!(result, Err(GraphqlError::ScopeInsufficient)));
            }
        }
    }
}

#[tokio::test]
async fn read_requires_the_exact_grant_target_and_a_mounted_plugin_domain() {
    let fixture = Fixture::new();
    let schema = schema(&fixture, HostSurfaceProfile::ServeMachine);
    let (lease, caller) = invocation(&["plugin:read"]);
    let allowed = run(&schema, &caller, READ).await.unwrap();
    assert!(allowed.errors.is_empty(), "{:?}", allowed.errors);

    let (_other, run_only) = invocation(&["plugin:run"]);
    let (_empty, ungranted) = invocation(&[]);
    for (caller, document) in [
        (&run_only, READ),
        (&ungranted, READ),
        (&caller, r#"{ plugin(id:"other") { id } }"#),
    ] {
        assert!(matches!(
            run(&schema, caller, document).await,
            Err(GraphqlError::ScopeInsufficient)
        ));
    }
    let registry_only =
        GraphqlSchema::new(HostSurfaceProfile::ServeMachine, fixture.registry.clone());
    assert!(matches!(
        run(&registry_only, &caller, READ).await,
        Err(GraphqlError::ScopeInsufficient)
    ));
    drop(lease);
}
