use super::*;
use async_graphql::parser::{
    parse_schema,
    types::{TypeKind, TypeSystemDefinition},
};
use noko_graphql::{
    GraphqlPrincipal, GraphqlProviderBundle, HostPrincipal, ScopePolicy, providers::*,
};

#[derive(Default)]
pub(super) struct Domains(Mutex<Vec<DomainCall>>);

#[derive(Clone, Debug)]
struct DomainCall {
    root: &'static str,
    id: String,
    scope: Scope,
    locally_trusted: bool,
}

fn origin() -> BotOrigin {
    BotOrigin {
        remote: "local".into(),
        server_id: Some("fixture-server-id".into()),
        server_name: Some("Fixture".into()),
        verified: true,
        connection: "local".into(),
        observed_at: "2026-12-01T04:00:00Z".into(),
    }
}

fn providers_list() -> ProviderListPayload {
    ProviderListPayload {
        providers: vec![],
        origin: Some(origin()),
    }
}

impl Domains {
    fn observe(&self, root: &'static str, principal: &BotPrincipal) {
        self.0.lock().unwrap().push(DomainCall {
            root,
            id: principal.id.clone(),
            scope: principal.scope,
            locally_trusted: principal.locally_trusted,
        });
    }
}

#[async_trait]
impl ProvidersProvider for Domains {
    async fn model_catalog(
        &self,
        _principal: &BotPrincipal,
        _provider_instance_id: Option<String>,
    ) -> Result<ModelCatalogPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: model_catalog")
    }
    async fn providers(
        &self,
        principal: &BotPrincipal,
    ) -> Result<ProviderListPayload, ProviderError> {
        self.observe("providers", principal);
        Ok(providers_list())
    }
    async fn provider(
        &self,
        _principal: &BotPrincipal,
        _instance_id: String,
    ) -> Result<ProviderPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: provider")
    }
    async fn refresh_providers(
        &self,
        principal: &BotPrincipal,
        input: RefreshProvidersInput,
    ) -> Result<ProviderListPayload, ProviderError> {
        assert_eq!(input.instance_id.as_deref(), Some("fixture-provider"));
        self.observe("refreshProviders", principal);
        Ok(providers_list())
    }
    async fn save_provider_instance(
        &self,
        _principal: &BotPrincipal,
        _input: SaveProviderInstanceInput,
    ) -> Result<ProviderPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: save_provider_instance")
    }
    async fn remove_provider_instance(
        &self,
        _principal: &BotPrincipal,
        _input: RemoveProviderInstanceInput,
    ) -> Result<ProviderListPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: remove_provider_instance")
    }
}

fn sdl_roots(graph: &GraphqlSchema) -> BTreeSet<(RootKind, String)> {
    const PROVIDER_FIELDS: &[&str] = &[
        "modelCatalog",
        "providers",
        "provider",
        "refreshProviders",
        "saveProviderInstance",
        "removeProviderInstance",
    ];
    let mut provider_count = 0;
    let mut provider_input_count = 0;
    let document = parse_schema(graph.sdl()).unwrap();
    let mut roots = BTreeSet::new();
    for node in document.definitions {
        let TypeSystemDefinition::Type(ty) = node else {
            continue;
        };
        if [
            "SaveProviderInstanceInput",
            "RefreshProvidersInput",
            "RemoveProviderInstanceInput",
        ]
        .contains(&ty.node.name.node.as_str())
        {
            let TypeKind::InputObject(input) = &ty.node.kind else {
                panic!("provider input is not an input object");
            };
            provider_input_count += 1;
            assert!(
                input
                    .fields
                    .iter()
                    .all(|field| field.node.name.node.as_str() != "remote")
            );
        }
        let kind = match ty.node.name.node.as_str() {
            "Query" => RootKind::Query,
            "Mutation" => RootKind::Mutation,
            _ => continue,
        };
        let TypeKind::Object(object) = ty.node.kind else {
            panic!("root is not an object")
        };
        for field in object.fields {
            let name = field.node.name.node.as_str();
            if PROVIDER_FIELDS.contains(&name) {
                provider_count += 1;
                assert!(
                    field
                        .node
                        .arguments
                        .iter()
                        .all(|argument| argument.node.name.node.as_str() != "remote"),
                    "{name} has a remote argument"
                );
            }
            assert!(roots.insert((kind, name.to_owned())));
        }
    }
    assert_eq!(
        provider_input_count, 3,
        "expected all provider inputs in the executable schema"
    );
    assert_eq!(
        provider_count,
        PROVIDER_FIELDS.len(),
        "expected all provider fields in the executable schema"
    );
    roots
}

async fn assert_executable_policy(graph: &GraphqlSchema, profile: HostSurfaceProfile) {
    for field in profile.roots() {
        assert_eq!(
            profile.required_scope(field.kind, field.name),
            Some(field.scope)
        );
        let operation = match field.kind {
            RootKind::Query => "query",
            RootKind::Mutation => "mutation",
        };
        // GraphQL validates this intentionally invalid selection before resolver dispatch.
        // A GraphQL response therefore proves admission without calling any provider.
        let query = format!(
            "{operation} {{ {} {{ invalidProfileFixtureField }} }}",
            field.name
        );
        let execute = |scope| {
            graph.execute_as(
                query.len(),
                Request::new(query.as_str()),
                host_caller(scope, "fixture", false),
            )
        };
        let result = execute(field.scope).await.unwrap_or_else(|error| {
            panic!(
                "{profile:?} did not admit {} at {:?}: {error:?}",
                field.name, field.scope
            );
        });
        assert!(
            !result.errors.is_empty(),
            "fixture selection unexpectedly valid for {}",
            field.name
        );
        let lower = match field.scope {
            Scope::Read => continue,
            Scope::Operate => Scope::Read,
            Scope::Admin => Scope::Operate,
        };
        assert!(
            matches!(
                execute(lower).await,
                Err(noko_graphql::GraphqlError::ScopeInsufficient)
            ),
            "{profile:?} admitted {} at {lower:?}",
            field.name
        );
    }
}

fn host_caller(scope: Scope, id: &str, locally_trusted: bool) -> GraphqlPrincipal {
    GraphqlPrincipal::Host(HostPrincipal {
        scope,
        registry: RegistryPrincipal {
            id: id.into(),
            locally_trusted,
            authoring: false,
        },
        authenticated: true,
        client_credential: true,
    })
}

struct FullSources(noko_server::plugin_ingress::PluginIngress);

#[async_trait]
impl PrincipalSources for FullSources {
    async fn plugin_token(&self, token: &str) -> PluginAuthentication {
        self.0.dispatch_http(token)
    }

    async fn client_token(
        &self,
        token: &str,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        if token == "admin" {
            return Ok(Some(AuthenticatedPrincipal {
                id: "administrator".into(),
                scope: Scope::Admin,
                authoring: false,
            }));
        }
        Sources.client_token(token).await
    }

    async fn browser_session(
        &self,
        headers: &HeaderMap,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
        Sources.browser_session(headers).await
    }
}

fn plugin_lease(registry: &PluginInvocationRegistry) -> noko_plugin::invocation::InvocationLease {
    use noko_plugin::{
        invocation::{InvocationEntry, InvocationRegistration, ManifestEntry, ScopeSet},
        manifest::PluginManifest,
    };
    let manifest = PluginManifest::parse(
        r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
host_scopes = ["plugin:read"]
"#,
    )
    .unwrap();
    let now = std::time::Instant::now();
    registry
        .issue(
            InvocationRegistration {
                entry: InvocationEntry::for_manifest(&manifest, ManifestEntry::Action("run"))
                    .unwrap(),
                workflow_session_id: None,
                caller_ceiling: ScopeSet::new(["plugin:read"]).unwrap(),
                confinement_established: true,
                expires_at: now + std::time::Duration::from_secs(60),
            },
            now,
        )
        .unwrap()
}

#[tokio::test]
async fn full_profiles_match_policy_and_dispatch_authenticated_domains_over_http() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let routines = Arc::new(RoutineProvider::new(
        Arc::clone(&store),
        root.join("events"),
        root.to_str().unwrap().to_owned(),
        None,
        None,
    ));
    let definition = Arc::new(DefinitionProvider::new(
        store,
        Arc::new(Authority(Mutex::new(vec![]))),
    ));
    let mut union = BTreeSet::new();
    for profile in [
        HostSurfaceProfile::ServeMachine,
        HostSurfaceProfile::ServeBrowser,
        HostSurfaceProfile::CliLibrary,
        HostSurfaceProfile::NokoApp,
    ] {
        let domains = Arc::new(Domains::default());
        let graph = Arc::new(GraphqlSchema::with_full_providers(
            profile,
            GraphqlProviderBundle {
                registry: Arc::new(Registry::default()),
                plugins: Arc::new(GraphPlugin::default()),
                routines: Arc::clone(&routines),
                definition: Arc::clone(&definition),
                handover: Arc::new(Provider::default()),
                execution: Arc::new(Execution),
                console: Arc::new(Console),
                configuration: Arc::new(Config),
                providers: domains.clone(),
            },
            false,
        ));
        let actual = sdl_roots(&graph);
        for (kind, name) in &actual {
            assert!(
                profile.required_scope(*kind, name).is_some(),
                "{profile:?}: {name}"
            );
        }
        let expected: BTreeSet<_> = profile
            .roots()
            .map(|field| (field.kind, field.name.to_owned()))
            .collect();
        assert_eq!(actual, expected, "{profile:?}");
        assert_executable_policy(&graph, profile).await;
        union.extend(actual.iter().cloned());

        // Mirrors supersededRoots in formal/NokoSpec/Services/RetainedScopePolicy.lean.
        let retired = [
            (RootKind::Query, "askConversations"),
            (RootKind::Query, "askConversation"),
            (RootKind::Query, "askActivity"),
            (RootKind::Query, "bots"),
            (RootKind::Query, "bot"),
            (RootKind::Query, "botActivity"),
            (RootKind::Query, "botMemory"),
            (RootKind::Query, "botMemoryHistory"),
            (RootKind::Query, "botMemoryDiff"),
            (RootKind::Query, "botJobHistory"),
            (RootKind::Query, "botSuggestions"),
            (RootKind::Query, "pairingGrants"),
            (RootKind::Query, "remotes"),
            (RootKind::Mutation, "startAsk"),
            (RootKind::Mutation, "sendAskMessage"),
            (RootKind::Mutation, "cancelAsk"),
            (RootKind::Mutation, "confirmAskAction"),
            (RootKind::Mutation, "dismissAskAction"),
            (RootKind::Mutation, "removeAskConversation"),
            (RootKind::Mutation, "createBot"),
            (RootKind::Mutation, "updateBot"),
            (RootKind::Mutation, "setBotPaused"),
            (RootKind::Mutation, "removeBot"),
            (RootKind::Mutation, "setBotListState"),
            (RootKind::Mutation, "answerBotRequest"),
            (RootKind::Mutation, "updateBotMemory"),
            (RootKind::Mutation, "undoBotMemoryChange"),
            (RootKind::Mutation, "captureBotFeedback"),
            (RootKind::Mutation, "runBotJob"),
            (RootKind::Mutation, "decideBotSuggestion"),
            (RootKind::Mutation, "mintPairingCode"),
            (RootKind::Mutation, "revokePairingGrant"),
            (RootKind::Mutation, "addRemote"),
            (RootKind::Mutation, "removeRemote"),
            (RootKind::Mutation, "useRemote"),
        ];
        for (kind, name) in retired {
            assert!(
                !actual.iter().any(|(_, field_name)| field_name == name),
                "{profile:?}: {name}"
            );
            assert_eq!(
                profile.required_scope(kind, name),
                None,
                "{profile:?}: {name}"
            );
            let operation = if kind == RootKind::Query {
                "query"
            } else {
                "mutation"
            };
            let query = format!("{operation} {{ {name} {{ __typename }} }}");
            let result = graph
                .execute_as(
                    query.len(),
                    Request::new(query),
                    host_caller(Scope::Admin, "owner", true),
                )
                .await;
            assert!(
                matches!(result, Err(noko_graphql::GraphqlError::ScopeInsufficient)),
                "{profile:?}: {name}"
            );
        }
        let invocation = PluginInvocationRegistry::new();
        let lease = plugin_lease(&invocation);
        let sources = FullSources(noko_server::plugin_ingress::PluginIngress::new(
            invocation,
            std::time::Instant::now,
        ));
        let app = Arc::new(HttpApplication::new(
            ServerAdmission {
                authority: "localhost".into(),
                origin: "http://localhost".into(),
                csrf_token: b"csrf".to_vec(),
                anonymous_scope: Some(Scope::Read),
            },
            graph,
            Arc::new(sources),
            ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
        ));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let stop = CancellationToken::new();
        let server = tokio::spawn(serve(
            listener,
            app,
            ConnectionLimits::default(),
            stop.clone(),
        ));
        for query in [
            "{ askConversations { __typename } }",
            "{ bots { __typename } }",
            "{ pairingGrants { __typename } }",
            "mutation { addRemote { __typename } }",
        ] {
            let (status, _) = post(address, "Authorization: Bearer admin\r\n", query).await;
            assert_eq!(status, 403, "{profile:?}: {query}");
        }
        let (status, result) = post(
            address,
            "Authorization: Bearer read\r\n",
            "{ providers { providers { instanceId } } }",
        )
        .await;
        assert_eq!(status, 200, "{profile:?}: {result}");
        assert_eq!(result["data"]["providers"]["providers"], json!([]));
        let calls = domains.0.lock().unwrap().clone();
        assert_eq!(calls.len(), 1);
        assert_eq!(
            (
                calls[0].root,
                calls[0].id.as_str(),
                calls[0].scope,
                calls[0].locally_trusted
            ),
            ("providers", "fixture", Scope::Read, false)
        );
        let plugin = zeroize::Zeroizing::new(format!(
            "Authorization: Bearer {}\r\n",
            lease.token().expose_secret()
        ));
        let (status, allowed) = post(address, &plugin, r#"{ plugin(id:"fixture") { id } }"#).await;
        assert_eq!(status, 200);
        assert_eq!(allowed["data"]["plugin"]["id"], "fixture");
        // Every mounted host root, in every domain, is forbidden to the plugin
        // token. The fixture providers panic if one is dispatched anyway.
        for field in profile.roots().filter(|field| field.name != "plugin") {
            let operation = match field.kind {
                RootKind::Query => "query",
                RootKind::Mutation => "mutation",
            };
            let query = format!("{operation} {{ {} }}", field.name);
            let (status, _) = post(address, &plugin, &query).await;
            assert_eq!(status, 403, "{profile:?}: {query}");
        }
        let (status, _) = post(
            address,
            &plugin,
            r#"subscription { plugin(id:"fixture") { id } }"#,
        )
        .await;
        assert_eq!(status, 403, "{profile:?}: subscription");
        assert_eq!(domains.0.lock().unwrap().len(), 1);
        stop.cancel();
        server.await.unwrap().unwrap();
    }
    assert!(union.contains(&(RootKind::Query, "providers".into())));
}
