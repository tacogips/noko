//! Regression checks related to `retained_unknown_denied`,
//! `superseded_root_denied_all_scopes`, and
//! `retained_document_rejects_any_superseded_root` in RetainedScopePolicy.lean.

use async_graphql_parser::{
    parse_schema,
    types::{TypeKind, TypeSystemDefinition},
};
use noko_graphql::{
    GraphqlError, GraphqlPreflight, HostSurfaceProfile, RootKind, Scope, ScopePolicy,
    validate_document,
};

mod registry_fixture {
    include!("workflow_registry_schema.rs");

    pub(super) fn schema(profile: HostSurfaceProfile) -> GraphqlSchema {
        GraphqlSchema::new(profile, Arc::new(Fixture::default()))
    }
}

mod provider_fixture {
    include!("providers_graphql.rs");

    pub(super) fn sdl() -> String {
        let provider = Arc::new(Mock::default());
        Schema::build(
            ProvidersQuery(provider.clone()),
            ProvidersMutation(provider),
            EmptySubscription,
        )
        .finish()
        .sdl()
    }
}

const PROFILES: [HostSurfaceProfile; 4] = [
    HostSurfaceProfile::ServeMachine,
    HostSurfaceProfile::ServeBrowser,
    HostSurfaceProfile::CliLibrary,
    HostSurfaceProfile::NokoApp,
];

// Mirrors supersededRoots in formal/NokoSpec/Services/RetainedScopePolicy.lean.
const SUPERSEDED: &[&str] = &[
    "pairingGrants",
    "remotes",
    "mintPairingCode",
    "revokePairingGrant",
    "addRemote",
    "removeRemote",
    "useRemote",
    "askConversations",
    "askConversation",
    "askActivity",
    "startAsk",
    "sendAskMessage",
    "cancelAsk",
    "confirmAskAction",
    "dismissAskAction",
    "removeAskConversation",
    "bots",
    "bot",
    "botActivity",
    "botMemory",
    "botMemoryHistory",
    "botMemoryDiff",
    "botJobHistory",
    "botSuggestions",
    "createBot",
    "updateBot",
    "removeBot",
    "setBotPaused",
    "setBotListState",
    "answerBotRequest",
    "updateBotMemory",
    "undoBotMemoryChange",
    "captureBotFeedback",
    "runBotJob",
    "decideBotSuggestion",
];

#[test]
fn every_profile_field_has_scope() {
    for profile in PROFILES {
        let schema = registry_fixture::schema(profile);
        for definition in parse_schema(schema.sdl()).unwrap().definitions {
            let TypeSystemDefinition::Type(definition) = definition else {
                continue;
            };
            let kind = match definition.node.name.node.as_str() {
                "Query" => RootKind::Query,
                "Mutation" => RootKind::Mutation,
                _ => continue,
            };
            let TypeKind::Object(object) = definition.node.kind else {
                panic!("root is not an object")
            };
            for field in object.fields {
                assert!(
                    profile
                        .required_scope(kind, field.node.name.node.as_str())
                        .is_some()
                );
            }
        }
        for field in profile.roots() {
            assert!(profile.required_scope(field.kind, field.name).is_some());
        }
        for kind in [RootKind::Query, RootKind::Mutation] {
            for field in ["__schema", "__type", "__typename"] {
                assert_eq!(profile.required_scope(kind, field), Some(Scope::Read));
            }
        }
    }
}

#[test]
fn no_superseded_root_in_any_profile() {
    for profile in PROFILES {
        for field in profile.roots() {
            assert!(
                !SUPERSEDED.contains(&field.name),
                "{profile:?}: {}",
                field.name
            );
        }
    }
}

fn validate(
    profile: HostSurfaceProfile,
    document: &str,
    selected: Option<&str>,
    scope: Scope,
) -> Result<(), GraphqlError> {
    validate_document(
        &GraphqlPreflight {
            raw_body_bytes: document.len(),
            operation_name: selected.map(str::to_owned),
        },
        document,
        scope,
        &profile,
    )
}

#[test]
fn unknown_root_denied() {
    for profile in PROFILES {
        assert!(validate(profile, "{ workflows { __typename } }", None, Scope::Read).is_ok());
        for scope in [Scope::Read, Scope::Operate, Scope::Admin] {
            for document in ["{ unknownRoot }", "mutation { unknownRoot }"] {
                assert!(matches!(
                    validate(profile, document, None, scope),
                    Err(GraphqlError::ScopeInsufficient)
                ));
            }
        }
    }
}

#[test]
fn multi_root_document_denied_if_any_insufficient() {
    for profile in PROFILES {
        let document =
            "query Selected { workflows { __typename } } mutation Hidden { saveProviderInstance }";
        assert!(validate(profile, document, Some("Selected"), Scope::Admin).is_ok());
        assert!(
            validate(
                profile,
                "query Selected { workflows { __typename } }",
                Some("Selected"),
                Scope::Read
            )
            .is_ok()
        );
        assert!(matches!(
            validate(profile, document, Some("Selected"), Scope::Read),
            Err(GraphqlError::ScopeInsufficient)
        ));
    }
}

#[test]
fn provider_fields_have_no_remote_argument() {
    let sdl = provider_fixture::sdl();
    let mut field_count = 0;
    for definition in parse_schema(sdl).unwrap().definitions {
        let TypeSystemDefinition::Type(definition) = definition else {
            continue;
        };
        let name = definition.node.name.node.as_str();
        if !matches!(name, "ProvidersQuery" | "ProvidersMutation") {
            continue;
        }
        let TypeKind::Object(object) = definition.node.kind else {
            panic!("provider root is not an object")
        };
        for field in object.fields {
            field_count += 1;
            assert!(
                field
                    .node
                    .arguments
                    .iter()
                    .all(|argument| argument.node.name.node.as_str() != "remote")
            );
        }
    }
    assert_eq!(field_count, 6, "expected all provider fields in SDL");
}
