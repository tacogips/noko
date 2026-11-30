use std::sync::{Arc, Mutex};

use async_graphql::{EmptySubscription, Request, Schema, async_trait::async_trait};
use noko_graphql::{Scope, ask::BotOrigin, bots::*};
use serde_json::json;

#[derive(Default)]
struct RecordingProvider(Mutex<Vec<String>>);

impl RecordingProvider {
    fn record(&self, caller: &BotPrincipal, call: String) {
        self.0
            .lock()
            .unwrap()
            .push(format!("{}:{}:{call}", caller.id, caller.locally_trusted));
    }
}

fn origin() -> BotOrigin {
    BotOrigin {
        remote: "local".into(),
        server_id: Some("server-1".into()),
        server_name: None,
        verified: true,
        connection: "local".into(),
        observed_at: "now".into(),
    }
}

fn bot(name: String, paused: bool) -> Bot {
    Bot {
        bot_id: "b".into(),
        name,
        purpose: Some("purpose".into()),
        persona_id: None,
        default_backend: None,
        default_model: None,
        provider_instance_id: None,
        workspace: None,
        paused,
        memory_upkeep: "nightly".into(),
        look_around: "off".into(),
        permission_wait_ms: 300000,
        created_at: "created".into(),
        updated_at: "updated".into(),
    }
}

#[async_trait]
impl BotsProvider for RecordingProvider {
    async fn bots(
        &self,
        principal: &BotPrincipal,
        filter: Option<BotFilter>,
    ) -> Result<BotListPayload, BotError> {
        let _ = filter;
        self.record(principal, "bots".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn bot(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        remote: Option<String>,
    ) -> Result<BotDetailPayload, BotError> {
        let _ = bot_id;
        let _ = remote;
        self.record(principal, "bot".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn bot_activity(
        &self,
        principal: &BotPrincipal,
        session_id: String,
        after_sequence: i32,
        limit: i32,
        wait_ms: i32,
        remote: Option<String>,
    ) -> Result<BotActivityPage, BotError> {
        self.record(
            principal,
            format!("activity:{session_id}:{after_sequence}:{limit}:{wait_ms}:{remote:?}"),
        );
        Ok(BotActivityPage {
            events: vec![],
            state: None,
            last_sequence: 9,
            first_retained_sequence: 2,
            truncated: true,
            activity_source: "acp".into(),
            session_status: "running".into(),
            origin: origin(),
        })
    }
    async fn bot_memory(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        remote: Option<String>,
    ) -> Result<BotMemoryPayload, BotError> {
        self.record(principal, format!("memory:{bot_id}:{remote:?}"));
        Ok(BotMemoryPayload {
            bot_id,
            markdown: "remember this".into(),
            instruction_count: 1,
            note_count: 2,
            changes: vec![],
            origin: origin(),
        })
    }
    async fn bot_memory_history(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        limit: i32,
        remote: Option<String>,
    ) -> Result<BotMemoryHistoryPayload, BotError> {
        self.record(principal, format!("history:{bot_id}:{limit}:{remote:?}"));
        Ok(BotMemoryHistoryPayload {
            changes: vec![],
            origin: origin(),
        })
    }
    async fn bot_memory_diff(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        change_id: String,
        remote: Option<String>,
    ) -> Result<BotMemoryDiffPayload, BotError> {
        let _ = bot_id;
        let _ = change_id;
        let _ = remote;
        self.record(principal, "bot_memory_diff".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn bot_job_history(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        job: Option<String>,
        limit: i32,
        remote: Option<String>,
    ) -> Result<BotJobHistoryPayload, BotError> {
        self.record(
            principal,
            format!("jobs:{bot_id}:{job:?}:{limit}:{remote:?}"),
        );
        Ok(BotJobHistoryPayload {
            runs: vec![BotJobRun {
                bot_id,
                job: "upkeep".into(),
                period_key: "today".into(),
                status: "succeeded".into(),
                session_id: Some("s1".into()),
                detail: None,
                started_at: "start".into(),
                finished_at: Some("end".into()),
            }],
            origin: origin(),
        })
    }
    async fn bot_suggestions(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        status: Option<String>,
        remote: Option<String>,
    ) -> Result<BotSuggestionListPayload, BotError> {
        self.record(
            principal,
            format!("suggestions:{bot_id}:{status:?}:{remote:?}"),
        );
        Ok(BotSuggestionListPayload {
            bot_id: bot_id.clone(),
            suggestions: vec![BotSuggestion {
                suggestion_id: "suggestion-1".into(),
                bot_id,
                title: "Investigate".into(),
                detail: Some("detail".into()),
                action: Some(BotSuggestionAction {
                    workflow_name: "inspect".into(),
                    input: async_graphql::Json(json!({"depth": 2})),
                }),
                status: "open".into(),
                created_at: "created".into(),
                source_session_id: None,
                accepted_at: None,
                accepted_by: None,
                dismissed_at: None,
                dismissed_by: None,
                dismiss_reason: None,
                started_session_id: None,
                origin: Some(origin()),
            }],
            origin: origin(),
        })
    }
    async fn create_bot(
        &self,
        principal: &BotPrincipal,
        input: CreateBotInput,
    ) -> Result<BotMutationPayload, BotError> {
        self.record(
            principal,
            format!("create:{}:{:?}:{:?}", input.name, input.id, input.remote),
        );
        Ok(BotMutationPayload {
            bot: bot(input.name, false),
            warnings: vec!["warning".into()],
            origin: origin(),
        })
    }
    async fn update_bot(
        &self,
        principal: &BotPrincipal,
        input: UpdateBotInput,
    ) -> Result<BotMutationPayload, BotError> {
        let _ = input;
        self.record(principal, "update_bot".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn set_bot_paused(
        &self,
        principal: &BotPrincipal,
        input: SetBotPausedInput,
    ) -> Result<BotMutationPayload, BotError> {
        self.record(
            principal,
            format!("pause:{}:{}:{:?}", input.bot_id, input.paused, input.remote),
        );
        Ok(BotMutationPayload {
            bot: bot("N".into(), input.paused),
            warnings: vec![],
            origin: origin(),
        })
    }
    async fn remove_bot(
        &self,
        principal: &BotPrincipal,
        input: RemoveBotInput,
    ) -> Result<BotMutationPayload, BotError> {
        let _ = input;
        self.record(principal, "remove_bot".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn set_bot_list_state(
        &self,
        principal: &BotPrincipal,
        input: SetBotListStateInput,
    ) -> Result<BotMutationPayload, BotError> {
        let _ = input;
        self.record(principal, "set_bot_list_state".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn answer_bot_request(
        &self,
        principal: &BotPrincipal,
        input: AnswerBotRequestInput,
    ) -> Result<BotRequestPayload, BotError> {
        self.record(
            principal,
            format!(
                "answer:{}:{:?}:{:?}:{:?}",
                input.request_id, input.option_id, input.decline, input.remote
            ),
        );
        Ok(BotRequestPayload {
            request_id: input.request_id,
            status: "answered".into(),
            outcome_option_id: input.option_id,
            resolved_by: Some("user".into()),
            origin: origin(),
        })
    }
    async fn update_bot_memory(
        &self,
        principal: &BotPrincipal,
        input: UpdateBotMemoryInput,
    ) -> Result<BotMemoryChangePayload, BotError> {
        let _ = input;
        self.record(principal, "update_bot_memory".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn undo_bot_memory_change(
        &self,
        principal: &BotPrincipal,
        input: UndoBotMemoryChangeInput,
    ) -> Result<BotMemoryChangePayload, BotError> {
        let _ = input;
        self.record(principal, "undo_bot_memory_change".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn capture_bot_feedback(
        &self,
        principal: &BotPrincipal,
        input: CaptureBotFeedbackInput,
    ) -> Result<BotMemoryChangePayload, BotError> {
        let _ = input;
        self.record(principal, "capture_bot_feedback".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn run_bot_job(
        &self,
        principal: &BotPrincipal,
        input: RunBotJobInput,
    ) -> Result<BotJobPayload, BotError> {
        let _ = input;
        self.record(principal, "run_bot_job".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
    async fn decide_bot_suggestion(
        &self,
        principal: &BotPrincipal,
        input: DecideBotSuggestionInput,
    ) -> Result<BotSuggestionPayload, BotError> {
        let _ = input;
        self.record(principal, "decide_bot_suggestion".into());
        Err(BotError {
            code: "UNAVAILABLE".into(),
            message: "provider unavailable".into(),
        })
    }
}

fn schema(provider: Arc<RecordingProvider>) -> Schema<BotsQuery, BotsMutation, EmptySubscription> {
    Schema::build(
        BotsQuery(provider.clone()),
        BotsMutation(provider),
        EmptySubscription,
    )
    .finish()
}
fn request(query: &str, scope: Scope) -> Request {
    Request::new(query).data(BotPrincipal {
        id: "caller".into(),
        locally_trusted: false,
        scope,
    })
}

#[tokio::test]
async fn activity_clamps_and_defaults_reach_the_provider() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    for query in [
        "{ botActivity(sessionId: \"s\", afterSequence: -4, limit: 0, waitMs: -3, remote: \"peer\") { lastSequence firstRetainedSequence truncated origin { serverId verified } } }",
        "{ botActivity(sessionId: \"s\", afterSequence: 8, limit: 999, waitMs: 99999) { lastSequence } }",
        "{ botActivity(sessionId: \"s\") { lastSequence } }",
    ] {
        let response = schema.execute(request(query, Scope::Read)).await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
    }
    assert_eq!(
        *provider.0.lock().unwrap(),
        vec![
            "caller:false:activity:s:0:1:0:Some(\"peer\")",
            "caller:false:activity:s:8:500:25000:None",
            "caller:false:activity:s:0:200:0:None",
        ]
    );
}

#[tokio::test]
async fn populated_selections_and_domain_arguments_are_forwarded() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    let memory = schema.execute(request("{ botMemory(botId: \"b\", remote: \"peer\") { botId markdown instructionCount noteCount origin { serverId } } }", Scope::Read)).await;
    assert!(memory.errors.is_empty(), "{:?}", memory.errors);
    assert_eq!(
        memory.data.into_json().unwrap(),
        json!({"botMemory":{"botId":"b","markdown":"remember this","instructionCount":1,"noteCount":2,"origin":{"serverId":"server-1"}}})
    );
    let history = schema
        .execute(request(
            "{ botMemoryHistory(botId: \"b\") { changes { changeId } } }",
            Scope::Read,
        ))
        .await;
    assert!(history.errors.is_empty(), "{:?}", history.errors);
    let jobs = schema.execute(request("{ botJobHistory(botId: \"b\", job: \"upkeep\", limit: 3, remote: \"peer\") { runs { botId job periodKey status sessionId } } }", Scope::Read)).await;
    assert!(jobs.errors.is_empty(), "{:?}", jobs.errors);
    assert_eq!(
        jobs.data.into_json().unwrap(),
        json!({"botJobHistory":{"runs":[{"botId":"b","job":"upkeep","periodKey":"today","status":"succeeded","sessionId":"s1"}]}})
    );
    let answer = schema.execute(request("mutation { answerBotRequest(input: {requestId: \"r\", optionId: \"allow\", decline: false, remote: \"peer\"}) { requestId status outcomeOptionId origin { serverId } } }", Scope::Operate)).await;
    assert!(answer.errors.is_empty(), "{:?}", answer.errors);
    assert_eq!(
        answer.data.into_json().unwrap(),
        json!({"answerBotRequest":{"requestId":"r","status":"answered","outcomeOptionId":"allow","origin":{"serverId":"server-1"}}})
    );
    assert_eq!(
        *provider.0.lock().unwrap(),
        vec![
            "caller:false:memory:b:Some(\"peer\")",
            "caller:false:history:b:50:None",
            "caller:false:jobs:b:Some(\"upkeep\"):3:Some(\"peer\")",
            "caller:false:answer:r:Some(\"allow\"):Some(false):Some(\"peer\")"
        ]
    );
}

#[tokio::test]
async fn scope_denial_and_provider_errors_do_not_fabricate_success() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    let query = "mutation { removeBot(input: {botId: \"b\"}) { bot { botId } } }";
    let denied = schema.execute(request(query, Scope::Operate)).await;
    assert!(!denied.errors.is_empty());
    assert!(provider.0.lock().unwrap().is_empty());
    let missing = schema.execute(Request::new(query)).await;
    assert!(!missing.errors.is_empty());
    assert!(provider.0.lock().unwrap().is_empty());
    let failed = schema.execute(request(query, Scope::Admin)).await;
    assert_eq!(failed.errors.len(), 1);
    assert_eq!(failed.errors[0].message, "provider unavailable");
    assert_eq!(*provider.0.lock().unwrap(), vec!["caller:false:remove_bot"]);
}

#[tokio::test]
async fn remaining_roots_dispatch_to_the_expected_provider_methods() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    let queries = [
        "{ bots(filter: {groupBy: \"workspace\", remote: \"peer\"}) { bots { bot { botId } } } }",
        "{ bot(botId: \"b\", remote: \"peer\") { bot { botId } } }",
        "{ botMemoryDiff(botId: \"b\", changeId: \"c\") { diffs { entry { recordId } } } }",
        "mutation { updateBot(input: {botId: \"b\", name: \"N\"}) { bot { botId } } }",
        "mutation { setBotListState(input: {botId: \"b\", pinned: true}) { bot { botId } } }",
        "mutation { updateBotMemory(input: {botId: \"b\", markdown: \"x\"}) { change { changeId } } }",
        "mutation { undoBotMemoryChange(input: {botId: \"b\", changeId: \"c\"}) { change { changeId } } }",
        "mutation { captureBotFeedback(input: {botId: \"b\", text: \"x\"}) { change { changeId } } }",
        "mutation { runBotJob(input: {botId: \"b\", job: \"upkeep\"}) { status } }",
        "mutation { decideBotSuggestion(input: {suggestionId: \"s\", decision: \"accept\"}) { suggestion { suggestionId } } }",
    ];
    for query in queries {
        let response = schema.execute(request(query, Scope::Operate)).await;
        assert_eq!(response.errors.len(), 1, "{query}: {:?}", response.errors);
        assert_eq!(
            response.errors[0].message, "provider unavailable",
            "{query}"
        );
    }
    assert_eq!(
        *provider.0.lock().unwrap(),
        [
            "bots",
            "bot",
            "bot_memory_diff",
            "update_bot",
            "set_bot_list_state",
            "update_bot_memory",
            "undo_bot_memory_change",
            "capture_bot_feedback",
            "run_bot_job",
            "decide_bot_suggestion"
        ]
        .map(|name| format!("caller:false:{name}"))
    );
}

#[tokio::test]
async fn populated_suggestions_and_serial_mutation_inputs() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    let result = schema.execute(request("{ botSuggestions(botId: \"b\", status: \"open\", remote: \"peer\") { botId suggestions { suggestionId title action { workflowName input } origin { serverId } } } }", Scope::Read)).await;
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    assert_eq!(
        result.data.into_json().unwrap(),
        json!({"botSuggestions": {"botId": "b", "suggestions": [{"suggestionId":"suggestion-1", "title":"Investigate", "action":{"workflowName":"inspect", "input":{"depth":2}}, "origin":{"serverId":"server-1"}}]}})
    );
    let result = schema.execute(request("mutation { first: createBot(input: {id: \"b\", name: \"N\", remote: \"peer\"}) { bot { botId name paused } warnings origin { serverId } } second: setBotPaused(input: {botId: \"b\", paused: true, remote: \"peer\"}) { bot { botId paused } } }", Scope::Operate)).await;
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    assert_eq!(
        result.data.into_json().unwrap(),
        json!({"first":{"bot":{"botId":"b","name":"N","paused":false},"warnings":["warning"],"origin":{"serverId":"server-1"}},"second":{"bot":{"botId":"b","paused":true}}})
    );
    assert_eq!(
        *provider.0.lock().unwrap(),
        vec![
            "caller:false:suggestions:b:Some(\"open\"):Some(\"peer\")",
            "caller:false:create:N:Some(\"b\"):Some(\"peer\")",
            "caller:false:pause:b:true:Some(\"peer\")"
        ]
    );
}

#[tokio::test]
async fn invalid_decision_is_rejected_before_provider_call() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    let response = schema.execute(request(
        "mutation { decideBotSuggestion(input:{suggestionId:\"sug\",decision:\"start\"}) { suggestion { status } } }",
        Scope::Operate,
    )).await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(
        response.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::Value::from("INVALID_BOT"))
    );
    assert!(provider.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn invalid_domains_never_reach_provider() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    for query in [
        "{ bots(filter:{groupBy:\"invalid\"}) { bots { bot { botId } } } }",
        "{ botJobHistory(botId:\"b\",job:\"invalid\") { runs { job } } }",
        "{ botSuggestions(botId:\"b\",status:\"invalid\") { botId } }",
        "mutation { createBot(input:{name:\"n\",memoryUpkeep:\"invalid\"}) { bot { botId } } }",
        "mutation { createBot(input:{name:\"n\",lookAround:\"invalid\"}) { bot { botId } } }",
        "mutation { updateBot(input:{botId:\"b\",memoryUpkeep:\"invalid\"}) { bot { botId } } }",
        "mutation { updateBot(input:{botId:\"b\",lookAround:\"invalid\"}) { bot { botId } } }",
        "mutation { runBotJob(input:{botId:\"b\",job:\"invalid\"}) { status } }",
        "mutation { decideBotSuggestion(input:{suggestionId:\"s\",decision:\"invalid\"}) { suggestion { status } } }",
    ] {
        let response = schema.execute(request(query, Scope::Operate)).await;
        assert_eq!(response.errors.len(), 1, "{query}: {:?}", response.errors);
        assert_eq!(
            response.errors[0].extensions.as_ref().unwrap().get("code"),
            Some(&async_graphql::Value::from("INVALID_BOT")),
            "{query}"
        );
        assert!(provider.0.lock().unwrap().is_empty(), "{query}");
    }
    let denied = schema
        .execute(request(
            "mutation { runBotJob(input:{botId:\"b\",job:\"invalid\"}) { status } }",
            Scope::Read,
        ))
        .await;
    assert_eq!(
        denied.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::Value::from("FORBIDDEN"))
    );
    assert!(provider.0.lock().unwrap().is_empty());
}

#[tokio::test]
async fn valid_and_omitted_domains_reach_provider() {
    let provider = Arc::new(RecordingProvider::default());
    let schema = schema(provider.clone());
    let mut queries = vec![
        "{ bots { bots { bot { botId } } } }".to_string(),
        "{ bots(filter:{groupBy:null}) { bots { bot { botId } } } }".to_string(),
        "{ botJobHistory(botId:\"b\") { runs { job } } }".to_string(),
        "{ botJobHistory(botId:\"b\",job:null) { runs { job } } }".to_string(),
        "{ botSuggestions(botId:\"b\") { botId } }".to_string(),
        "{ botSuggestions(botId:\"b\",status:null) { botId } }".to_string(),
        "mutation { createBot(input:{name:\"n\",memoryUpkeep:null,lookAround:null}) { bot { botId } } }".to_string(),
        "mutation { updateBot(input:{botId:\"b\"}) { bot { botId } } }".to_string(),
    ];
    for value in ["none", "workspace"] {
        queries.push(format!(
            "{{ bots(filter:{{groupBy:\"{value}\"}}) {{ bots {{ bot {{ botId }} }} }} }}"
        ));
    }
    for value in ["upkeep", "look-around"] {
        queries.push(format!(
            "{{ botJobHistory(botId:\"b\",job:\"{value}\") {{ runs {{ job }} }} }}"
        ));
        queries.push(format!(
            "mutation {{ runBotJob(input:{{botId:\"b\",job:\"{value}\"}}) {{ status }} }}"
        ));
    }
    for value in ["open", "accepted", "started", "dismissed"] {
        queries.push(format!(
            "{{ botSuggestions(botId:\"b\",status:\"{value}\") {{ botId }} }}"
        ));
    }
    for value in ["off", "nightly", "weekly"] {
        for field in ["memoryUpkeep", "lookAround"] {
            queries.push(format!("mutation {{ createBot(input:{{name:\"n\",{field}:\"{value}\"}}) {{ bot {{ botId }} }} }}"));
            queries.push(format!("mutation {{ updateBot(input:{{botId:\"b\",{field}:\"{value}\"}}) {{ bot {{ botId }} }} }}"));
        }
    }
    for value in ["accept", "dismiss"] {
        queries.push(format!("mutation {{ decideBotSuggestion(input:{{suggestionId:\"s\",decision:\"{value}\"}}) {{ suggestion {{ status }} }} }}"));
    }
    for query in queries {
        let before = provider.0.lock().unwrap().len();
        let response = schema.execute(request(&query, Scope::Operate)).await;
        assert_eq!(
            provider.0.lock().unwrap().len(),
            before + 1,
            "{query}: {:?}",
            response.errors
        );
        assert!(
            response.errors.iter().all(|error| error
                .extensions
                .as_ref()
                .and_then(|ext| ext.get("code"))
                != Some(&async_graphql::Value::from("INVALID_BOT"))),
            "{query}"
        );
    }
}
