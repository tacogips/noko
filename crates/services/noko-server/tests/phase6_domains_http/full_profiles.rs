use super::*;
use async_graphql::parser::{
    parse_schema,
    types::{TypeKind, TypeSystemDefinition},
};
use noko_graphql::{GraphqlProviderBundle, ScopePolicy, ask::*, bots::*, providers::*};

#[derive(Default)]
pub(super) struct Domains(Mutex<Vec<DomainCall>>);

#[derive(Clone, Debug)]
struct DomainCall {
    root: &'static str,
    id: String,
    scope: Scope,
    locally_trusted: bool,
}

fn matches_read_request(calls: &[DomainCall], id: &str, scope: Scope) -> bool {
    calls.len() == 3
        && ["askConversations", "bots", "providers"]
            .iter()
            .all(|root| calls.iter().filter(|call| call.root == *root).count() == 1)
        && calls
            .iter()
            .all(|call| call.id == id && call.scope == scope && !call.locally_trusted)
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

fn ask_list() -> AskConversationListPayload {
    AskConversationListPayload {
        conversations: vec![],
        origin: origin(),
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

    fn observe_ask(&self, root: &'static str, principal: AskPrincipal) {
        self.0.lock().unwrap().push(DomainCall {
            root,
            id: principal.id,
            scope: principal.scope,
            locally_trusted: !principal.paired,
        });
    }
}

impl AskProvider for Domains {
    fn conversations(
        &self,
        principal: AskPrincipal,
        _remote: Option<String>,
    ) -> AskFuture<'_, AskConversationListPayload> {
        self.observe_ask("askConversations", principal);
        Box::pin(async { Ok(ask_list()) })
    }
    fn conversation(
        &self,
        _principal: AskPrincipal,
        _id: String,
        _remote: Option<String>,
    ) -> AskFuture<'_, AskConversationPayload> {
        unreachable!("unexpected fixture dispatch: conversation")
    }
    fn activity(
        &self,
        _principal: AskPrincipal,
        _id: String,
        _after: i32,
        _limit: i32,
        _wait_ms: i32,
        _remote: Option<String>,
    ) -> AskFuture<'_, AskActivityPage> {
        unreachable!("unexpected fixture dispatch: activity")
    }
    fn start(
        &self,
        _principal: AskPrincipal,
        _input: StartAskInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        unreachable!("unexpected fixture dispatch: start")
    }
    fn send(
        &self,
        _principal: AskPrincipal,
        _input: SendAskMessageInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        unreachable!("unexpected fixture dispatch: send")
    }
    fn cancel(
        &self,
        _principal: AskPrincipal,
        _input: AskConversationInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        unreachable!("unexpected fixture dispatch: cancel")
    }
    fn proposal(
        &self,
        _principal: AskPrincipal,
        _input: AskActionInput,
    ) -> AskFuture<'_, Box<dyn AskProposal>> {
        unreachable!("unexpected fixture dispatch: proposal")
    }
    fn dismiss(
        &self,
        _principal: AskPrincipal,
        _input: AskActionInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        unreachable!("unexpected fixture dispatch: dismiss")
    }
    fn remove(
        &self,
        principal: AskPrincipal,
        input: AskConversationInput,
    ) -> AskFuture<'_, AskConversationListPayload> {
        assert_eq!(input.conversation_id, "fixture-conversation");
        self.observe_ask("removeAskConversation", principal);
        Box::pin(async { Ok(ask_list()) })
    }
}

#[async_trait]
impl BotsProvider for Domains {
    async fn bots(
        &self,
        principal: &BotPrincipal,
        _filter: Option<BotFilter>,
    ) -> Result<BotListPayload, BotError> {
        self.observe("bots", principal);
        Ok(BotListPayload {
            bots: vec![],
            groups: vec![],
            origin: Some(origin()),
        })
    }
    async fn bot(
        &self,
        _principal: &BotPrincipal,
        _bot_id: String,
        _remote: Option<String>,
    ) -> Result<BotDetailPayload, BotError> {
        unreachable!("unexpected fixture dispatch: bot")
    }
    async fn bot_activity(
        &self,
        _principal: &BotPrincipal,
        _session_id: String,
        _after_sequence: i32,
        _limit: i32,
        _wait_ms: i32,
        _remote: Option<String>,
    ) -> Result<BotActivityPage, BotError> {
        unreachable!("unexpected fixture dispatch: bot_activity")
    }
    async fn bot_memory(
        &self,
        _principal: &BotPrincipal,
        _bot_id: String,
        _remote: Option<String>,
    ) -> Result<BotMemoryPayload, BotError> {
        unreachable!("unexpected fixture dispatch: bot_memory")
    }
    async fn bot_memory_history(
        &self,
        _principal: &BotPrincipal,
        _bot_id: String,
        _limit: i32,
        _remote: Option<String>,
    ) -> Result<BotMemoryHistoryPayload, BotError> {
        unreachable!("unexpected fixture dispatch: bot_memory_history")
    }
    async fn bot_memory_diff(
        &self,
        _principal: &BotPrincipal,
        _bot_id: String,
        _change_id: String,
        _remote: Option<String>,
    ) -> Result<BotMemoryDiffPayload, BotError> {
        unreachable!("unexpected fixture dispatch: bot_memory_diff")
    }
    async fn bot_job_history(
        &self,
        _principal: &BotPrincipal,
        _bot_id: String,
        _job: Option<String>,
        _limit: i32,
        _remote: Option<String>,
    ) -> Result<BotJobHistoryPayload, BotError> {
        unreachable!("unexpected fixture dispatch: bot_job_history")
    }
    async fn bot_suggestions(
        &self,
        _principal: &BotPrincipal,
        _bot_id: String,
        _status: Option<String>,
        _remote: Option<String>,
    ) -> Result<BotSuggestionListPayload, BotError> {
        unreachable!("unexpected fixture dispatch: bot_suggestions")
    }
    async fn create_bot(
        &self,
        _principal: &BotPrincipal,
        _input: CreateBotInput,
    ) -> Result<BotMutationPayload, BotError> {
        unreachable!("unexpected fixture dispatch: create_bot")
    }
    async fn update_bot(
        &self,
        _principal: &BotPrincipal,
        _input: UpdateBotInput,
    ) -> Result<BotMutationPayload, BotError> {
        unreachable!("unexpected fixture dispatch: update_bot")
    }
    async fn set_bot_paused(
        &self,
        _principal: &BotPrincipal,
        _input: SetBotPausedInput,
    ) -> Result<BotMutationPayload, BotError> {
        unreachable!("unexpected fixture dispatch: set_bot_paused")
    }
    async fn remove_bot(
        &self,
        _principal: &BotPrincipal,
        _input: RemoveBotInput,
    ) -> Result<BotMutationPayload, BotError> {
        unreachable!("unexpected fixture dispatch: remove_bot")
    }
    async fn set_bot_list_state(
        &self,
        _principal: &BotPrincipal,
        _input: SetBotListStateInput,
    ) -> Result<BotMutationPayload, BotError> {
        unreachable!("unexpected fixture dispatch: set_bot_list_state")
    }
    async fn answer_bot_request(
        &self,
        principal: &BotPrincipal,
        input: AnswerBotRequestInput,
    ) -> Result<BotRequestPayload, BotError> {
        assert_eq!(input.request_id, "fixture-request");
        self.observe("answerBotRequest", principal);
        Ok(BotRequestPayload {
            request_id: input.request_id,
            status: "resolved".into(),
            outcome_option_id: input.option_id,
            resolved_by: Some(principal.id.clone()),
            origin: origin(),
        })
    }
    async fn update_bot_memory(
        &self,
        _principal: &BotPrincipal,
        _input: UpdateBotMemoryInput,
    ) -> Result<BotMemoryChangePayload, BotError> {
        unreachable!("unexpected fixture dispatch: update_bot_memory")
    }
    async fn undo_bot_memory_change(
        &self,
        _principal: &BotPrincipal,
        _input: UndoBotMemoryChangeInput,
    ) -> Result<BotMemoryChangePayload, BotError> {
        unreachable!("unexpected fixture dispatch: undo_bot_memory_change")
    }
    async fn capture_bot_feedback(
        &self,
        _principal: &BotPrincipal,
        _input: CaptureBotFeedbackInput,
    ) -> Result<BotMemoryChangePayload, BotError> {
        unreachable!("unexpected fixture dispatch: capture_bot_feedback")
    }
    async fn run_bot_job(
        &self,
        _principal: &BotPrincipal,
        _input: RunBotJobInput,
    ) -> Result<BotJobPayload, BotError> {
        unreachable!("unexpected fixture dispatch: run_bot_job")
    }
    async fn decide_bot_suggestion(
        &self,
        _principal: &BotPrincipal,
        _input: DecideBotSuggestionInput,
    ) -> Result<BotSuggestionPayload, BotError> {
        unreachable!("unexpected fixture dispatch: decide_bot_suggestion")
    }
}

#[async_trait]
impl ProvidersProvider for Domains {
    async fn model_catalog(
        &self,
        _principal: &BotPrincipal,
        _provider_instance_id: Option<String>,
        _remote: Option<String>,
    ) -> Result<ModelCatalogPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: model_catalog")
    }
    async fn providers(
        &self,
        principal: &BotPrincipal,
        _remote: Option<String>,
    ) -> Result<ProviderListPayload, ProviderError> {
        self.observe("providers", principal);
        Ok(providers_list())
    }
    async fn provider(
        &self,
        _principal: &BotPrincipal,
        _instance_id: String,
        _remote: Option<String>,
    ) -> Result<ProviderPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: provider")
    }
    async fn pairing_grants(
        &self,
        principal: &BotPrincipal,
    ) -> Result<PairingGrantListPayload, ProviderError> {
        self.observe("pairingGrants", principal);
        Ok(PairingGrantListPayload { grants: vec![] })
    }
    async fn remotes(&self, _principal: &BotPrincipal) -> Result<RemoteListPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: remotes")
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
    async fn mint_pairing_code(
        &self,
        _principal: &BotPrincipal,
        _input: MintPairingCodeInput,
    ) -> Result<PairingCodePayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: mint_pairing_code")
    }
    async fn revoke_pairing_grant(
        &self,
        _principal: &BotPrincipal,
        _input: RevokePairingGrantInput,
    ) -> Result<PairingGrantListPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: revoke_pairing_grant")
    }
    async fn add_remote(
        &self,
        _principal: &BotPrincipal,
        _input: AddRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: add_remote")
    }
    async fn remove_remote(
        &self,
        _principal: &BotPrincipal,
        _input: RemoveRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: remove_remote")
    }
    async fn use_remote(
        &self,
        _principal: &BotPrincipal,
        _input: UseRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError> {
        unreachable!("unexpected fixture dispatch: use_remote")
    }
}

fn sdl_roots(graph: &GraphqlSchema) -> BTreeSet<(RootKind, String)> {
    let document = parse_schema(graph.sdl()).unwrap();
    let mut roots = BTreeSet::new();
    for node in document.definitions {
        let TypeSystemDefinition::Type(ty) = node else {
            continue;
        };
        let kind = match ty.node.name.node.as_str() {
            "Query" => RootKind::Query,
            "Mutation" => RootKind::Mutation,
            _ => continue,
        };
        let TypeKind::Object(object) = ty.node.kind else {
            panic!("root is not an object")
        };
        for field in object.fields {
            assert!(roots.insert((kind, field.node.name.node.to_string())));
        }
    }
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
            graph.execute_authenticated(
                query.len(),
                Request::new(query.as_str()),
                scope,
                RegistryPrincipal {
                    id: "fixture".into(),
                    locally_trusted: false,
                    authoring: false,
                },
                PluginPrincipal::Host,
                RoutinePrincipal {
                    scope,
                    machine: false,
                    authenticated: true,
                },
                true,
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

struct FullSources(noko_server::plugin_ingress::PluginIngress);

#[async_trait]
impl PrincipalSources for FullSources {
    async fn plugin_token(&self, token: &str) -> PluginAuthentication {
        self.0.dispatch_http(token)
    }

    async fn client_token(&self, token: &str) -> Option<AuthenticatedPrincipal> {
        if token == "admin" {
            return Some(AuthenticatedPrincipal {
                id: "administrator".into(),
                scope: Scope::Admin,
                authoring: false,
            });
        }
        Sources.client_token(token).await
    }

    async fn browser_session(&self, headers: &HeaderMap) -> Option<AuthenticatedPrincipal> {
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
                ask: domains.clone(),
                bots: domains.clone(),
                providers: domains.clone(),
            },
            false,
        ));
        let actual = sdl_roots(&graph);
        let expected: BTreeSet<_> = profile
            .roots()
            .map(|field| (field.kind, field.name.to_owned()))
            .collect();
        assert_eq!(actual, expected, "{profile:?}");
        assert_executable_policy(&graph, profile).await;
        union.extend(actual);

        let local_query = "{ askConversations { origin { serverId } } bots { groups { key } } }";
        for scope in [Scope::Read, Scope::Operate] {
            let response = graph
                .execute_authenticated(
                    local_query.len(),
                    Request::new(local_query),
                    scope,
                    RegistryPrincipal {
                        id: "local-owner".into(),
                        locally_trusted: true,
                        authoring: false,
                    },
                    PluginPrincipal::Host,
                    RoutinePrincipal {
                        scope,
                        machine: false,
                        authenticated: false,
                    },
                    false,
                )
                .await
                .unwrap();
            assert!(
                response.errors.is_empty(),
                "{profile:?}: {:?}",
                response.errors
            );
            let calls = std::mem::take(&mut *domains.0.lock().unwrap());
            assert_eq!(calls.len(), 2, "{profile:?}: {calls:?}");
            for call in calls {
                assert_eq!(call.id, "local-owner");
                assert_eq!(call.scope, scope);
                assert!(call.locally_trusted);
            }
        }

        let multi = "query Safe { bots { groups { key } } } query Restricted { pairingGrants { grants { grantId } } }";
        let denied = graph
            .execute_authenticated(
                multi.len(),
                Request::new(multi).operation_name("Safe"),
                Scope::Read,
                RegistryPrincipal {
                    id: "local-owner".into(),
                    locally_trusted: true,
                    authoring: false,
                },
                PluginPrincipal::Host,
                RoutinePrincipal {
                    scope: Scope::Read,
                    machine: false,
                    authenticated: false,
                },
                false,
            )
            .await;
        assert!(matches!(
            denied,
            Err(noko_graphql::GraphqlError::ScopeInsufficient)
        ));
        assert!(domains.0.lock().unwrap().is_empty());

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
        let reads = "{ askConversations { origin { serverId } } bots { groups { key } } providers { providers { instanceId } } }";
        let bearer_start = domains.0.lock().unwrap().len();
        let (status, read) = post(address, "Authorization: Bearer read\r\n", reads).await;
        let bearer_calls = domains.0.lock().unwrap()[bearer_start..].to_vec();
        assert!(
            matches_read_request(&bearer_calls, "fixture", Scope::Read),
            "{profile:?}: {bearer_calls:?}"
        );
        assert!(!matches_read_request(
            &bearer_calls,
            "fixture",
            Scope::Operate
        ));
        assert!(!matches_read_request(
            &bearer_calls,
            "browser",
            Scope::Operate
        ));
        assert_eq!(status, 200, "{profile:?}");
        assert!(read.get("errors").is_none(), "{profile:?}: {read}");
        assert_eq!(
            read["data"]["askConversations"]["origin"]["serverId"],
            "fixture-server-id"
        );
        assert_eq!(read["data"]["bots"]["groups"], json!([]));
        assert_eq!(read["data"]["providers"]["providers"], json!([]));

        let writes = r#"mutation { removeAskConversation(input:{conversationId:"fixture-conversation"}) { conversations { conversationId } } answerBotRequest(input:{requestId:"fixture-request", optionId:"approved"}) { resolvedBy } refreshProviders(input:{instanceId:"fixture-provider"}) { providers { instanceId } } }"#;
        let (status, write) = post(address, "Authorization: Bearer operate\r\n", writes).await;
        assert_eq!(status, 200, "{profile:?}");
        assert!(write.get("errors").is_none(), "{profile:?}: {write}");
        assert_eq!(
            write["data"]["removeAskConversation"]["conversations"],
            json!([])
        );
        assert_eq!(write["data"]["answerBotRequest"]["resolvedBy"], "fixture");
        assert_eq!(write["data"]["refreshProviders"]["providers"], json!([]));

        let admin = "{ pairingGrants { grants { grantId } } }";
        let (status, _) = post(address, "Authorization: Bearer operate\r\n", admin).await;
        assert_eq!(status, 403);
        let (status, authorized) = post(address, "Authorization: Bearer admin\r\n", admin).await;
        assert_eq!(status, 200);
        assert_eq!(authorized["data"]["pairingGrants"]["grants"], json!([]));

        let (status, _) = post(address, "", reads).await;
        assert_eq!(
            status, 403,
            "anonymous request reached an authenticated domain"
        );
        let plugin = zeroize::Zeroizing::new(format!(
            "Authorization: Bearer {}\r\n",
            lease.token().expose_secret()
        ));
        let (status, allowed) = post(address, &plugin, r#"{ plugin(id:"fixture") { id } }"#).await;
        assert_eq!(status, 200);
        assert_eq!(allowed["data"]["plugin"]["id"], "fixture");
        let (status, _) = post(address, &plugin, reads).await;
        assert_eq!(status, 403, "plugin invocation reached an owner domain");
        let (status, remote) = post(
            address,
            "Authorization: Bearer read\r\n",
            r#"{ askConversations(remote:"fixture-peer") { conversations { conversationId } } }"#,
        )
        .await;
        assert_eq!(status, 200);
        assert_eq!(remote["errors"][0]["extensions"]["code"], "FORBIDDEN");

        let browser =
            "Origin: http://localhost\r\nX-Noko-CSRF: csrf\r\nCookie: noko_session=fixture\r\n";
        let browser_start = domains.0.lock().unwrap().len();
        let (status, result) = post(address, browser, reads).await;
        let browser_calls = domains.0.lock().unwrap()[browser_start..].to_vec();
        assert!(
            matches_read_request(&browser_calls, "browser", Scope::Operate),
            "{profile:?}: {browser_calls:?}"
        );
        assert!(!matches_read_request(
            &browser_calls,
            "browser",
            Scope::Read
        ));
        assert!(!matches_read_request(
            &browser_calls,
            "fixture",
            Scope::Read
        ));
        assert_eq!(status, 200);
        assert!(result.get("errors").is_none(), "{profile:?}: {result}");

        let seen = domains.0.lock().unwrap().clone();
        assert_eq!(seen.len(), 10, "{profile:?}: {seen:?}");
        for DomainCall {
            root,
            id,
            scope,
            locally_trusted,
        } in seen
        {
            assert!(!locally_trusted, "{profile:?}: {root}");
            if root == "pairingGrants" {
                assert_eq!((id.as_str(), scope), ("administrator", Scope::Admin));
            } else if id == "browser" {
                assert_eq!(scope, Scope::Operate);
                assert!(matches!(root, "askConversations" | "bots" | "providers"));
            } else {
                let expected = if matches!(root, "askConversations" | "bots" | "providers") {
                    Scope::Read
                } else {
                    Scope::Operate
                };
                assert_eq!((id.as_str(), scope), ("fixture", expected));
            }
        }
        stop.cancel();
        server.await.unwrap().unwrap();
    }
    assert_eq!(
        union
            .iter()
            .filter(|(kind, _)| *kind == RootKind::Query)
            .count(),
        32
    );
    assert_eq!(
        union
            .iter()
            .filter(|(kind, _)| *kind == RootKind::Mutation)
            .count(),
        66
    );
}
