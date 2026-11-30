use async_graphql::{EmptySubscription, Request, Schema};
use noko_graphql::{Scope, ask::*};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct Fixture(Arc<Mutex<Vec<String>>>, Arc<Mutex<Vec<String>>>);
fn failure<T>() -> AskFuture<'static, T> {
    Box::pin(async {
        Err(AskControlError {
            code: "domain_code".into(),
            message: "domain error".into(),
        })
    })
}
struct Proposal(Arc<Mutex<Vec<String>>>, Arc<Mutex<Vec<String>>>, bool);
impl AskProposal for Proposal {
    fn kind(&self) -> AskActionKind {
        self.0.lock().unwrap().push("kind".into());
        AskActionKind::ApplyWorkflow
    }
    fn confirm(
        self: Box<Self>,
        principal: AskPrincipal,
    ) -> AskFuture<'static, AskConversationPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0
            .lock()
            .unwrap()
            .push(format!("confirm:{:?}", principal.scope));
        if self.2 {
            Box::pin(async { Ok(owned_payload()) })
        } else {
            failure()
        }
    }
}
impl AskProvider for Fixture {
    fn conversations(
        &self,
        principal: AskPrincipal,
        remote: Option<String>,
    ) -> AskFuture<'_, AskConversationListPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0
            .lock()
            .unwrap()
            .push(format!("conversations:{:?}:{remote:?}", principal.scope));
        failure()
    }
    fn conversation(
        &self,
        principal: AskPrincipal,
        id: String,
        remote: Option<String>,
    ) -> AskFuture<'_, AskConversationPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        if id == "owned" {
            return if principal.id == "pair-a" {
                Box::pin(async { Ok(owned_payload()) })
            } else {
                denied()
            };
        }
        self.0.lock().unwrap().push(format!(
            "conversation:{:?}:{id}:{remote:?}",
            principal.scope
        ));
        failure()
    }
    fn activity(
        &self,
        principal: AskPrincipal,
        id: String,
        after: i32,
        limit: i32,
        wait: i32,
        remote: Option<String>,
    ) -> AskFuture<'_, AskActivityPage> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0
            .lock()
            .unwrap()
            .push(format!("activity:{id}:{after}:{limit}:{wait}:{remote:?}"));
        failure()
    }
    fn start(
        &self,
        principal: AskPrincipal,
        input: StartAskInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0.lock().unwrap().push(format!(
            "start:{:?}:{}:{}:{:?}:{:?}:{:?}:{:?}",
            principal.scope,
            principal.paired,
            input.message,
            input.context.map(|c| (c.kind, c.id)),
            input
                .selection
                .map(|s| (s.vendor, s.provider_instance_id, s.model, s.effort)),
            input.draft_definition.map(|v| v.0),
            input.remote
        ));
        failure()
    }
    fn send(
        &self,
        principal: AskPrincipal,
        input: SendAskMessageInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0.lock().unwrap().push(format!(
            "send:{:?}:{}:{}:{:?}:{:?}:{:?}",
            principal.scope,
            input.conversation_id,
            input.message,
            input.context.map(|c| (c.kind, c.id)),
            input.draft_definition.map(|v| v.0),
            input.remote
        ));
        failure()
    }
    fn cancel(
        &self,
        principal: AskPrincipal,
        input: AskConversationInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0.lock().unwrap().push(format!(
            "cancel:{:?}:{}:{:?}",
            principal.scope, input.conversation_id, input.remote
        ));
        failure()
    }
    fn proposal(
        &self,
        principal: AskPrincipal,
        input: AskActionInput,
    ) -> AskFuture<'_, Box<dyn AskProposal>> {
        self.1.lock().unwrap().push(principal.id.clone());
        if input.conversation_id == "owned"
            && (principal.id != "pair-a" || input.action_id != "owned-action")
        {
            return denied();
        }
        self.0.lock().unwrap().push(format!(
            "proposal:{}:{}:{:?}",
            input.conversation_id, input.action_id, input.remote
        ));
        let proposal = Proposal(
            self.0.clone(),
            self.1.clone(),
            input.conversation_id == "owned",
        );
        Box::pin(async move { Ok(Box::new(proposal) as Box<dyn AskProposal>) })
    }
    fn dismiss(
        &self,
        principal: AskPrincipal,
        input: AskActionInput,
    ) -> AskFuture<'_, AskConversationPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0.lock().unwrap().push(format!(
            "dismiss:{:?}:{}:{}:{:?}",
            principal.scope, input.conversation_id, input.action_id, input.remote
        ));
        failure()
    }
    fn remove(
        &self,
        principal: AskPrincipal,
        input: AskConversationInput,
    ) -> AskFuture<'_, AskConversationListPayload> {
        self.1.lock().unwrap().push(principal.id.clone());
        self.0.lock().unwrap().push(format!(
            "remove:{:?}:{}:{:?}",
            principal.scope, input.conversation_id, input.remote
        ));
        failure()
    }
}
#[tokio::test]
async fn scope_clamps_and_proposal_order() {
    let fixture = Arc::new(Fixture::default());
    let schema = Schema::build(
        AskQuery(fixture.clone()),
        AskMutation(fixture.clone()),
        EmptySubscription,
    )
    .finish();
    let query = "{ askActivity(conversationId: \"c\", afterSequence: -5, limit: 900, waitMs: 90000, remote: \"peer\") { lastSequence } }";
    let missing = schema.execute(query).await;
    assert_eq!(missing.errors.len(), 1);
    assert!(fixture.0.lock().unwrap().is_empty());
    let activity = schema
        .execute(Request::new(query).data(AskPrincipal {
            id: "local-owner".into(),
            scope: Scope::Read,
            paired: false,
        }))
        .await;
    assert_eq!(
        activity.errors[0]
            .extensions
            .as_ref()
            .unwrap()
            .get("code")
            .unwrap()
            .to_string(),
        "\"domain_code\""
    );
    assert_eq!(
        fixture.0.lock().unwrap().as_slice(),
        ["activity:c:0:500:25000:Some(\"peer\")"]
    );
    let confirm = "mutation { confirmAskAction(input: {conversationId: \"c\", actionId: \"a\"}) { warnings } }";
    let denied = schema
        .execute(Request::new(confirm).data(AskPrincipal {
            id: "local-owner".into(),
            scope: Scope::Read,
            paired: false,
        }))
        .await;
    assert_eq!(denied.errors.len(), 1);
    assert_eq!(fixture.0.lock().unwrap().len(), 1);
    let result = schema
        .execute(Request::new(confirm).data(AskPrincipal {
            id: "local-owner".into(),
            scope: Scope::Operate,
            paired: false,
        }))
        .await;
    assert_eq!(result.errors.len(), 1);
    assert_eq!(
        fixture.0.lock().unwrap().as_slice(),
        [
            "activity:c:0:500:25000:Some(\"peer\")",
            "proposal:c:a:None",
            "kind",
            "confirm:Operate"
        ]
    );
}

#[tokio::test]
async fn every_root_forwards_inputs_and_authority() {
    let fixture = Arc::new(Fixture::default());
    let schema = Schema::build(
        AskQuery(fixture.clone()),
        AskMutation(fixture.clone()),
        EmptySubscription,
    )
    .finish();
    let cases = [
        (
            Scope::Read,
            "{ askConversations(remote: \"r\") { conversations { title } } }",
            "conversations:Read:Some(\"r\")",
        ),
        (
            Scope::Read,
            "{ askConversation(conversationId: \"c\", remote: \"r\") { warnings } }",
            "conversation:Read:c:Some(\"r\")",
        ),
        (
            Scope::Read,
            "{ askActivity(conversationId: \"c\", limit: -10, waitMs: -1) { lastSequence } }",
            "activity:c:0:1:0:None",
        ),
        (
            Scope::Read,
            "{ askActivity(conversationId: \"c\") { lastSequence } }",
            "activity:c:0:200:0:None",
        ),
        (
            Scope::Operate,
            "mutation { startAsk(input: {message: \"hi\", context: {kind: \"bot\", id: \"b\"}, selection: {vendor: \"v\", providerInstanceId: \"p\", model: \"m\", effort: \"e\"}, draftDefinition: {x: 1}, remote: \"r\"}) { warnings } }",
            "start:Operate:false:hi:Some((\"bot\", Some(\"b\"))):Some((Some(\"v\"), Some(\"p\"), Some(\"m\"), Some(\"e\"))):Some(Object {\"x\": Number(1)}):Some(\"r\")",
        ),
        (
            Scope::Operate,
            "mutation { sendAskMessage(input: {conversationId: \"c\", message: \"hi\", context: {kind: \"bot\", id: \"b\"}, draftDefinition: {x: 1}, remote: \"r\"}) { warnings } }",
            "send:Operate:c:hi:Some((\"bot\", Some(\"b\"))):Some(Object {\"x\": Number(1)}):Some(\"r\")",
        ),
        (
            Scope::Operate,
            "mutation { cancelAsk(input: {conversationId: \"c\", remote: \"r\"}) { warnings } }",
            "cancel:Operate:c:Some(\"r\")",
        ),
        (
            Scope::Operate,
            "mutation { dismissAskAction(input: {conversationId: \"c\", actionId: \"a\", remote: \"r\"}) { warnings } }",
            "dismiss:Operate:c:a:Some(\"r\")",
        ),
        (
            Scope::Operate,
            "mutation { removeAskConversation(input: {conversationId: \"c\", remote: \"r\"}) { conversations { title } } }",
            "remove:Operate:c:Some(\"r\")",
        ),
    ];
    for (scope, query, expected) in cases {
        if scope == Scope::Operate {
            let before = fixture.0.lock().unwrap().len();
            let denied = schema
                .execute(Request::new(query).data(AskPrincipal {
                    id: "local-owner".into(),
                    scope: Scope::Read,
                    paired: false,
                }))
                .await;
            assert_eq!(denied.errors.len(), 1, "{query}");
            assert_eq!(fixture.0.lock().unwrap().len(), before, "{query}");
        }
        let response = schema
            .execute(Request::new(query).data(AskPrincipal {
                id: "local-owner".into(),
                scope,
                paired: false,
            }))
            .await;
        assert_eq!(response.errors.len(), 1, "{query}: {:?}", response.errors);
        assert_eq!(response.errors[0].message, "domain error", "{query}");
        assert_eq!(fixture.0.lock().unwrap().last().unwrap(), expected);
        assert_eq!(fixture.1.lock().unwrap().last().unwrap(), "local-owner");
    }
}

#[tokio::test]
async fn paired_remote_selectors_are_denied_before_dispatch() {
    let fixture = Arc::new(Fixture::default());
    let schema = Schema::build(
        AskQuery(fixture.clone()),
        AskMutation(fixture.clone()),
        EmptySubscription,
    )
    .finish();
    let queries = [
        "{ askConversations(remote: \"peer\") { conversations { title } } }",
        "{ askConversation(conversationId: \"c\", remote: \"*\") { warnings } }",
        "{ askActivity(conversationId: \"c\", remote: \"peer\") { lastSequence } }",
        "mutation { startAsk(input: {message: \"hi\", remote: \"peer\"}) { warnings } }",
        "mutation { sendAskMessage(input: {conversationId: \"c\", message: \"hi\", remote: \"peer\"}) { warnings } }",
        "mutation { cancelAsk(input: {conversationId: \"c\", remote: \"peer\"}) { warnings } }",
        "mutation { confirmAskAction(input: {conversationId: \"c\", actionId: \"a\", remote: \"peer\"}) { warnings } }",
        "mutation { dismissAskAction(input: {conversationId: \"c\", actionId: \"a\", remote: \"peer\"}) { warnings } }",
        "mutation { removeAskConversation(input: {conversationId: \"c\", remote: \"peer\"}) { conversations { title } } }",
    ];
    for query in queries {
        let response = schema
            .execute(Request::new(query).data(AskPrincipal {
                id: "local-owner".into(),
                scope: Scope::Admin,
                paired: true,
            }))
            .await;
        assert_eq!(response.errors[0].message, "remote_forbidden", "{query}");
        assert!(fixture.0.lock().unwrap().is_empty(), "{query}");
    }
    for query in [
        "{ askConversations { conversations { title } } }",
        "{ askConversations(remote: \"local\") { conversations { title } } }",
    ] {
        let response = schema
            .execute(Request::new(query).data(AskPrincipal {
                id: "local-owner".into(),
                scope: Scope::Read,
                paired: true,
            }))
            .await;
        assert_eq!(response.errors[0].message, "domain error");
    }
    assert_eq!(fixture.0.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn paired_turn_authority_reaches_provider() {
    let fixture = Arc::new(Fixture::default());
    let schema = Schema::build(
        AskQuery(fixture.clone()),
        AskMutation(fixture.clone()),
        EmptySubscription,
    )
    .finish();
    let query = "mutation { startAsk(input: {message: \"hi\", remote: \"local\"}) { warnings } }";
    let response = schema
        .execute(Request::new(query).data(AskPrincipal {
            id: "local-owner".into(),
            scope: Scope::Operate,
            paired: true,
        }))
        .await;
    assert_eq!(response.errors[0].message, "domain error");
    assert!(fixture.0.lock().unwrap()[0].starts_with("start:Operate:true:hi:"));
}

fn denied<T>() -> AskFuture<'static, T> {
    Box::pin(async {
        Err(AskControlError {
            code: "not_found".into(),
            message: "not found".into(),
        })
    })
}

fn owned_payload() -> AskConversationPayload {
    AskConversationPayload {
        conversation: AskConversation {
            conversation_id: "owned".into(),
            title: "owned title".into(),
            context: AskContext {
                kind: "test".into(),
                id: None,
            },
            selection: AskSelection {
                vendor: None,
                provider_instance_id: None,
                model: None,
                effort: None,
            },
            turn: None,
            usage: AskUsage {
                turns: 0,
                tool_calls: 0,
                tool_bytes: 0,
            },
            created_at: "now".into(),
            updated_at: "now".into(),
        },
        messages: vec![],
        actions: vec![],
        limits: AskLimits {
            user_message_bytes: 0,
            assistant_message_bytes: 0,
            messages_per_conversation: 0,
            conversations_per_store: 0,
            history_messages: 0,
            history_message_characters: 0,
            turns_per_conversation: 0,
            tool_calls_per_turn: 0,
            tool_calls_per_conversation: 0,
            tool_result_bytes: 0,
            tool_bytes_per_turn: 0,
            tool_bytes_per_conversation: 0,
            rounds_per_turn: 0,
            turn_deadline_seconds: 0,
            draft_definition_bytes: 0,
            actions_per_turn: 0,
            action_lifetime_seconds: 0,
            context_summary_bytes: 0,
        },
        warnings: vec![],
        origin: BotOrigin {
            remote: "local".into(),
            server_id: None,
            server_name: None,
            verified: true,
            connection: "local".into(),
            observed_at: "now".into(),
        },
    }
}

#[tokio::test]
async fn distinct_paired_callers_are_owner_bound() {
    let fixture = Arc::new(Fixture::default());
    let schema = Schema::build(
        AskQuery(fixture.clone()),
        AskMutation(fixture.clone()),
        EmptySubscription,
    )
    .finish();
    let query = "{ askConversation(conversationId: \"owned\") { conversation { title } } }";
    let confirm = "mutation { confirmAskAction(input: {conversationId: \"owned\", actionId: \"owned-action\"}) { conversation { title } } }";
    for (id, allowed) in [("pair-b", false), ("pair-a", true)] {
        for operation in [query, confirm] {
            let result = schema
                .execute(Request::new(operation).data(AskPrincipal {
                    id: id.into(),
                    scope: Scope::Operate,
                    paired: true,
                }))
                .await;
            assert_eq!(
                result.errors.is_empty(),
                allowed,
                "{id}: {operation}: {:?}",
                result.errors
            );
            if allowed {
                assert!(result.data.to_string().contains("owned title"));
            } else {
                assert_eq!(result.errors[0].message, "not found");
            }
        }
    }
    assert_eq!(
        *fixture.1.lock().unwrap(),
        ["pair-b", "pair-b", "pair-a", "pair-a", "pair-a"]
    );
}

#[tokio::test]
async fn blank_identity_is_rejected_before_dispatch() {
    let fixture = Arc::new(Fixture::default());
    let schema = Schema::build(
        AskQuery(fixture.clone()),
        AskMutation(fixture.clone()),
        EmptySubscription,
    )
    .finish();
    for id in ["", "  "] {
        let response = schema
            .execute(
                Request::new("{ askConversations { conversations { title } } }").data(
                    AskPrincipal {
                        id: id.into(),
                        scope: Scope::Admin,
                        paired: true,
                    },
                ),
            )
            .await;
        assert_eq!(response.errors[0].message, "unauthenticated");
    }
    assert!(fixture.1.lock().unwrap().is_empty());
}
