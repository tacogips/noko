//! Typed Bot GraphQL contract shared with host-injected providers.
use crate::ask::{BotActivityEvent, BotActivityPlan, BotActivityState, BotOrigin};
use async_graphql::{InputObject, Json, SimpleObject};

#[derive(Clone, SimpleObject)]
pub struct Bot {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "name")]
    pub name: String,
    #[graphql(name = "purpose")]
    pub purpose: Option<String>,
    #[graphql(name = "personaId")]
    pub persona_id: Option<String>,
    #[graphql(name = "defaultBackend")]
    pub default_backend: Option<String>,
    #[graphql(name = "defaultModel")]
    pub default_model: Option<String>,
    #[graphql(name = "providerInstanceId")]
    pub provider_instance_id: Option<String>,
    #[graphql(name = "workspace")]
    pub workspace: Option<String>,
    #[graphql(name = "paused")]
    pub paused: bool,
    #[graphql(name = "memoryUpkeep")]
    pub memory_upkeep: String,
    #[graphql(name = "lookAround")]
    pub look_around: String,
    #[graphql(name = "permissionWaitMs")]
    pub permission_wait_ms: i32,
    #[graphql(name = "createdAt")]
    pub created_at: String,
    #[graphql(name = "updatedAt")]
    pub updated_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct BotCounts {
    #[graphql(name = "needsYou")]
    pub needs_you: i32,
    #[graphql(name = "working")]
    pub working: i32,
    #[graphql(name = "waiting")]
    pub waiting: i32,
    #[graphql(name = "planned")]
    pub planned: i32,
}

#[derive(Clone, SimpleObject)]
pub struct BotListState {
    #[graphql(name = "pinned")]
    pub pinned: bool,
    #[graphql(name = "manualOrder")]
    pub manual_order: Option<i32>,
    #[graphql(name = "snoozedUntil")]
    pub snoozed_until: Option<String>,
    #[graphql(name = "snoozedAt")]
    pub snoozed_at: Option<String>,
    #[graphql(name = "settledAt")]
    pub settled_at: Option<String>,
    #[graphql(name = "settledBy")]
    pub settled_by: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotBoardItem {
    #[graphql(name = "itemKind")]
    pub item_kind: String,
    #[graphql(name = "itemId")]
    pub item_id: String,
    #[graphql(name = "group")]
    pub group: String,
    #[graphql(name = "title")]
    pub title: String,
    #[graphql(name = "workflowId")]
    pub workflow_id: Option<String>,
    #[graphql(name = "stepId")]
    pub step_id: Option<String>,
    #[graphql(name = "nodeId")]
    pub node_id: Option<String>,
    #[graphql(name = "backend")]
    pub backend: Option<String>,
    #[graphql(name = "model")]
    pub model: Option<String>,
    #[graphql(name = "startedAt")]
    pub started_at: Option<String>,
    #[graphql(name = "elapsedMs")]
    pub elapsed_ms: Option<i32>,
    #[graphql(name = "lastActivityAt")]
    pub last_activity_at: Option<String>,
    #[graphql(name = "status")]
    pub status: String,
    #[graphql(name = "waitingReason")]
    pub waiting_reason: Option<String>,
    #[graphql(name = "limitedResetAt")]
    pub limited_reset_at: Option<String>,
    #[graphql(name = "activitySource")]
    pub activity_source: String,
    #[graphql(name = "doingNow")]
    pub doing_now: Option<String>,
    #[graphql(name = "checklist")]
    pub checklist: Vec<BotActivityPlan>,
    #[graphql(name = "pendingRequests")]
    pub pending_requests: Vec<BotPendingRequest>,
    #[graphql(name = "answerPath")]
    pub answer_path: Option<String>,
    #[graphql(name = "question")]
    pub question: Option<BotBoardQuestion>,
    #[graphql(name = "lastResult")]
    pub last_result: Option<String>,
    #[graphql(name = "sessionId")]
    pub session_id: Option<String>,
    #[graphql(name = "bumpedAt")]
    pub bumped_at: Option<String>,
    #[graphql(name = "listState")]
    pub list_state: BotListState,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotPendingRequest {
    #[graphql(name = "requestId")]
    pub request_id: String,
    #[graphql(name = "title")]
    pub title: Option<String>,
    #[graphql(name = "options")]
    pub options: Vec<BotPermissionOption>,
    #[graphql(name = "createdAt")]
    pub created_at: String,
    #[graphql(name = "expiresAt")]
    pub expires_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct BotPermissionOption {
    #[graphql(name = "optionId")]
    pub option_id: String,
    #[graphql(name = "name")]
    pub name: String,
    #[graphql(name = "kind")]
    pub kind: String,
}

#[derive(Clone, SimpleObject)]
pub struct BotBoardQuestion {
    #[graphql(name = "questionId")]
    pub question_id: String,
    #[graphql(name = "text")]
    pub text: String,
    #[graphql(name = "optionIds")]
    pub option_ids: Vec<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotBoard {
    #[graphql(name = "needsYou")]
    pub needs_you: Vec<BotBoardItem>,
    #[graphql(name = "inProgress")]
    pub in_progress: Vec<BotBoardItem>,
    #[graphql(name = "waiting")]
    pub waiting: Vec<BotBoardItem>,
    #[graphql(name = "planned")]
    pub planned: Vec<BotBoardItem>,
    #[graphql(name = "closed")]
    pub closed: Vec<BotBoardItem>,
    #[graphql(name = "closedTotal")]
    pub closed_total: i32,
}

#[derive(Clone, SimpleObject)]
pub struct BotOverviewRow {
    #[graphql(name = "bot")]
    pub bot: Bot,
    #[graphql(name = "counts")]
    pub counts: BotCounts,
    #[graphql(name = "inProgress")]
    pub in_progress: Vec<BotBoardItem>,
    #[graphql(name = "lastActivityAt")]
    pub last_activity_at: Option<String>,
    #[graphql(name = "lastResult")]
    pub last_result: Option<String>,
    #[graphql(name = "listState")]
    pub list_state: BotListState,
    #[graphql(name = "section")]
    pub section: String,
    #[graphql(name = "workspaceGroup")]
    pub workspace_group: String,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotWorkspaceGroup {
    #[graphql(name = "key")]
    pub key: String,
    #[graphql(name = "needsYou")]
    pub needs_you: bool,
    #[graphql(name = "botIds")]
    pub bot_ids: Vec<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotRoutine {
    #[graphql(name = "routineId")]
    pub routine_id: String,
    #[graphql(name = "name")]
    pub name: String,
    #[graphql(name = "workflowName")]
    pub workflow_name: String,
    #[graphql(name = "status")]
    pub status: String,
    #[graphql(name = "nextRunAt")]
    pub next_run_at: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotListPayload {
    #[graphql(name = "bots")]
    pub bots: Vec<BotOverviewRow>,
    #[graphql(name = "groups")]
    pub groups: Vec<BotWorkspaceGroup>,
    #[graphql(name = "origin")]
    pub origin: Option<BotOrigin>,
}

#[derive(Clone, SimpleObject)]
pub struct BotDetailPayload {
    #[graphql(name = "bot")]
    pub bot: Bot,
    #[graphql(name = "board")]
    pub board: BotBoard,
    #[graphql(name = "routines")]
    pub routines: Vec<BotRoutine>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
    #[graphql(name = "suggestions")]
    pub suggestions: Vec<BotSuggestion>,
    #[graphql(name = "jobs")]
    pub jobs: Vec<BotJobSummary>,
    #[graphql(name = "memory")]
    pub memory: BotMemorySummary,
}

#[derive(Clone, SimpleObject)]
pub struct BotMutationPayload {
    #[graphql(name = "bot")]
    pub bot: Bot,
    #[graphql(name = "warnings")]
    pub warnings: Vec<String>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, InputObject)]
pub struct BotFilter {
    #[graphql(name = "groupBy")]
    pub group_by: Option<String>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct CreateBotInput {
    #[graphql(name = "id")]
    pub id: Option<String>,
    #[graphql(name = "name")]
    pub name: String,
    #[graphql(name = "purpose")]
    pub purpose: Option<String>,
    #[graphql(name = "personaId")]
    pub persona_id: Option<String>,
    #[graphql(name = "defaultBackend")]
    pub default_backend: Option<String>,
    #[graphql(name = "defaultModel")]
    pub default_model: Option<String>,
    #[graphql(name = "providerInstanceId")]
    pub provider_instance_id: Option<String>,
    #[graphql(name = "workspace")]
    pub workspace: Option<String>,
    #[graphql(name = "memoryUpkeep")]
    pub memory_upkeep: Option<String>,
    #[graphql(name = "lookAround")]
    pub look_around: Option<String>,
    #[graphql(name = "permissionWaitMs")]
    pub permission_wait_ms: Option<i32>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct UpdateBotInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "name")]
    pub name: Option<String>,
    #[graphql(name = "purpose")]
    pub purpose: Option<String>,
    #[graphql(name = "personaId")]
    pub persona_id: Option<String>,
    #[graphql(name = "defaultBackend")]
    pub default_backend: Option<String>,
    #[graphql(name = "defaultModel")]
    pub default_model: Option<String>,
    #[graphql(name = "providerInstanceId")]
    pub provider_instance_id: Option<String>,
    #[graphql(name = "workspace")]
    pub workspace: Option<String>,
    #[graphql(name = "memoryUpkeep")]
    pub memory_upkeep: Option<String>,
    #[graphql(name = "lookAround")]
    pub look_around: Option<String>,
    #[graphql(name = "permissionWaitMs")]
    pub permission_wait_ms: Option<i32>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct SetBotPausedInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "paused")]
    pub paused: bool,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct RemoveBotInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct SetBotListStateInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "itemKind")]
    pub item_kind: Option<String>,
    #[graphql(name = "itemId")]
    pub item_id: Option<String>,
    #[graphql(name = "pinned")]
    pub pinned: Option<bool>,
    #[graphql(name = "manualOrder")]
    pub manual_order: Option<i32>,
    #[graphql(name = "snoozedUntil")]
    pub snoozed_until: Option<String>,
    #[graphql(name = "clearSnooze")]
    pub clear_snooze: Option<bool>,
    #[graphql(name = "settled")]
    pub settled: Option<bool>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityPage {
    #[graphql(name = "events")]
    pub events: Vec<BotActivityEvent>,
    #[graphql(name = "state")]
    pub state: Option<BotActivityState>,
    #[graphql(name = "lastSequence")]
    pub last_sequence: i32,
    #[graphql(name = "firstRetainedSequence")]
    pub first_retained_sequence: i32,
    #[graphql(name = "truncated")]
    pub truncated: bool,
    #[graphql(name = "activitySource")]
    pub activity_source: String,
    #[graphql(name = "sessionStatus")]
    pub session_status: String,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, InputObject)]
pub struct AnswerBotRequestInput {
    #[graphql(name = "requestId")]
    pub request_id: String,
    #[graphql(name = "optionId")]
    pub option_id: Option<String>,
    #[graphql(name = "decline")]
    pub decline: Option<bool>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotRequestPayload {
    #[graphql(name = "requestId")]
    pub request_id: String,
    #[graphql(name = "status")]
    pub status: String,
    #[graphql(name = "outcomeOptionId")]
    pub outcome_option_id: Option<String>,
    #[graphql(name = "resolvedBy")]
    pub resolved_by: Option<String>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemorySummary {
    #[graphql(name = "instructionCount")]
    pub instruction_count: i32,
    #[graphql(name = "noteCount")]
    pub note_count: i32,
    #[graphql(name = "lastChangedAt")]
    pub last_changed_at: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryPayload {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "markdown")]
    pub markdown: String,
    #[graphql(name = "instructionCount")]
    pub instruction_count: i32,
    #[graphql(name = "noteCount")]
    pub note_count: i32,
    #[graphql(name = "changes")]
    pub changes: Vec<BotMemoryChange>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryHistoryPayload {
    #[graphql(name = "changes")]
    pub changes: Vec<BotMemoryChange>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryDiffPayload {
    #[graphql(name = "diffs")]
    pub diffs: Vec<BotMemoryEntryDiff>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryEntryDiff {
    #[graphql(name = "entry")]
    pub entry: BotMemoryChangeEntry,
    #[graphql(name = "changes")]
    pub changes: Vec<BotMemoryDiffField>,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryDiffField {
    #[graphql(name = "path")]
    pub path: String,
    #[graphql(name = "op")]
    pub op: String,
    #[graphql(name = "beforeJSON")]
    pub before_json: Option<String>,
    #[graphql(name = "afterJSON")]
    pub after_json: Option<String>,
    #[graphql(name = "encoding")]
    pub encoding: Option<String>,
    #[graphql(name = "beforeSHA256")]
    pub before_sha256: Option<String>,
    #[graphql(name = "afterSHA256")]
    pub after_sha256: Option<String>,
    #[graphql(name = "beforeByteCount")]
    pub before_byte_count: Option<i32>,
    #[graphql(name = "afterByteCount")]
    pub after_byte_count: Option<i32>,
    #[graphql(name = "prefixByteCount")]
    pub prefix_byte_count: Option<i32>,
    #[graphql(name = "suffixByteCount")]
    pub suffix_byte_count: Option<i32>,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryChangePayload {
    #[graphql(name = "change")]
    pub change: BotMemoryChange,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryChange {
    #[graphql(name = "changeId")]
    pub change_id: String,
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "actor")]
    pub actor: String,
    #[graphql(name = "reason")]
    pub reason: String,
    #[graphql(name = "evidenceRefs")]
    pub evidence_refs: Vec<String>,
    #[graphql(name = "createdAt")]
    pub created_at: String,
    #[graphql(name = "entries")]
    pub entries: Vec<BotMemoryChangeEntry>,
    #[graphql(name = "redacted")]
    pub redacted: bool,
    #[graphql(name = "downgraded")]
    pub downgraded: bool,
    #[graphql(name = "ignoredInstructionChanges")]
    pub ignored_instruction_changes: i32,
}

#[derive(Clone, SimpleObject)]
pub struct BotMemoryChangeEntry {
    #[graphql(name = "recordId")]
    pub record_id: i32,
    #[graphql(name = "op")]
    pub op: String,
    #[graphql(name = "fromVersion")]
    pub from_version: Option<i32>,
    #[graphql(name = "toVersion")]
    pub to_version: i32,
}

#[derive(Clone, InputObject)]
pub struct UpdateBotMemoryInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "markdown")]
    pub markdown: String,
    #[graphql(name = "reason")]
    pub reason: Option<String>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct UndoBotMemoryChangeInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "changeId")]
    pub change_id: Option<String>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct CaptureBotFeedbackInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "sessionId")]
    pub session_id: Option<String>,
    #[graphql(name = "taskId")]
    pub task_id: Option<String>,
    #[graphql(name = "text")]
    pub text: Option<String>,
    #[graphql(name = "topic")]
    pub topic: Option<String>,
    #[graphql(name = "fromFindings")]
    pub from_findings: Option<bool>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotSuggestion {
    #[graphql(name = "suggestionId")]
    pub suggestion_id: String,
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "title")]
    pub title: String,
    #[graphql(name = "detail")]
    pub detail: Option<String>,
    #[graphql(name = "action")]
    pub action: Option<BotSuggestionAction>,
    #[graphql(name = "status")]
    pub status: String,
    #[graphql(name = "createdAt")]
    pub created_at: String,
    #[graphql(name = "sourceSessionId")]
    pub source_session_id: Option<String>,
    #[graphql(name = "acceptedAt")]
    pub accepted_at: Option<String>,
    #[graphql(name = "acceptedBy")]
    pub accepted_by: Option<String>,
    #[graphql(name = "dismissedAt")]
    pub dismissed_at: Option<String>,
    #[graphql(name = "dismissedBy")]
    pub dismissed_by: Option<String>,
    #[graphql(name = "dismissReason")]
    pub dismiss_reason: Option<String>,
    #[graphql(name = "startedSessionId")]
    pub started_session_id: Option<String>,
    #[graphql(name = "origin")]
    pub origin: Option<BotOrigin>,
}

#[derive(Clone, SimpleObject)]
pub struct BotSuggestionAction {
    #[graphql(name = "workflowName")]
    pub workflow_name: String,
    #[graphql(name = "input")]
    pub input: Json<serde_json::Value>,
}

#[derive(Clone, SimpleObject)]
pub struct BotSuggestionListPayload {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "suggestions")]
    pub suggestions: Vec<BotSuggestion>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotSuggestionPayload {
    #[graphql(name = "suggestion")]
    pub suggestion: BotSuggestion,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotJobSummary {
    #[graphql(name = "job")]
    pub job: String,
    #[graphql(name = "schedule")]
    pub schedule: String,
    #[graphql(name = "lastRun")]
    pub last_run: Option<BotJobRun>,
}

#[derive(Clone, SimpleObject)]
pub struct BotJobHistoryPayload {
    #[graphql(name = "runs")]
    pub runs: Vec<BotJobRun>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotJobRun {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "job")]
    pub job: String,
    #[graphql(name = "periodKey")]
    pub period_key: String,
    #[graphql(name = "status")]
    pub status: String,
    #[graphql(name = "sessionId")]
    pub session_id: Option<String>,
    #[graphql(name = "detail")]
    pub detail: Option<String>,
    #[graphql(name = "startedAt")]
    pub started_at: String,
    #[graphql(name = "finishedAt")]
    pub finished_at: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotJobPayload {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "job")]
    pub job: String,
    #[graphql(name = "periodKey")]
    pub period_key: Option<String>,
    #[graphql(name = "status")]
    pub status: String,
    #[graphql(name = "sessionId")]
    pub session_id: Option<String>,
    #[graphql(name = "detail")]
    pub detail: Option<String>,
    #[graphql(name = "origin")]
    pub origin: BotOrigin,
    #[graphql(name = "changeSet")]
    pub change_set: Option<BotMemoryChange>,
    #[graphql(name = "suggestions")]
    pub suggestions: Option<Vec<BotSuggestion>>,
}

#[derive(Clone, InputObject)]
pub struct DecideBotSuggestionInput {
    #[graphql(name = "suggestionId")]
    pub suggestion_id: String,
    #[graphql(name = "decision")]
    pub decision: String,
    #[graphql(name = "run")]
    pub run: Option<bool>,
    #[graphql(name = "reason")]
    pub reason: Option<String>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct RunBotJobInput {
    #[graphql(name = "botId")]
    pub bot_id: String,
    #[graphql(name = "job")]
    pub job: String,
    #[graphql(name = "force")]
    pub force: Option<bool>,
    #[graphql(name = "remote")]
    pub remote: Option<String>,
}
