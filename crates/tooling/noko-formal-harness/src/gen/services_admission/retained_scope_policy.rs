//! Generator definitions for Services.RetainedScopePolicy.

const FIELDS: &[&str] = &[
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
    "workflows",
    "workflow",
    "workflowExecution",
    "workflowDefinitionHistory",
    "workflowDefinition",
    "workflowDefinitionDiff",
    "routines",
    "routine",
    "taskHandover",
    "tasksAwaitingHandover",
    "consoleInstances",
    "consoleInstance",
    "opsOverview",
    "configuration",
    "modelCatalog",
    "providers",
    "provider",
    "plugins",
    "plugin",
    "registerMutableWorkflow",
    "updateMutableWorkflow",
    "deleteMutableWorkflow",
    "activateWorkflow",
    "deactivateWorkflow",
    "consolidateWorkflows",
    "executeWorkflow",
    "rerunSession",
    "resumeSession",
    "stopSession",
    "continueSession",
    "updateWorkflowDefinition",
    "updateWorkflowDefinitionPrompt",
    "restoreWorkflowDefinition",
    "undoWorkflowDefinition",
    "redoWorkflowDefinition",
    "importWorkflowDefinition",
    "exportWorkflowDefinition",
    "createRoutine",
    "completeRoutine",
    "setRoutineStatus",
    "setRoutineOverlapPolicy",
    "deleteRoutine",
    "requestTaskHandover",
    "answerTask",
    "takeoverTask",
    "heartbeatAttempt",
    "reportAttempt",
    "refreshProviders",
    "runPluginAction",
    "saveProviderInstance",
    "removeProviderInstance",
    "updateAssistantConfiguration",
    "updateAppearanceConfiguration",
    "updateHTTPServerConfiguration",
    "createProfileConfiguration",
    "removeProfileConfiguration",
    "switchProfileConfiguration",
    "addWorkflowDirectoryConfiguration",
    "updateWorkflowStorageConfiguration",
    "updateWorkflowInstanceConfiguration",
    "registerEventSourceConfiguration",
    "enablePlugin",
    "disablePlugin",
    "__schema",
    "__type",
    "__typename",
    "fixtureUnknown",
];

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    let v = |kind| serde_json::json!({"kind":kind,"fields":{}});
    if function == "supersededRoots" {
        return vec![serde_json::json!({})];
    }
    let mut values = Vec::new();
    for root in ["query", "mutation"] {
        for field in FIELDS {
            for scope in ["read", "operate", "admin"] {
                let value = match function {
                    "retainedRequiredScope" => serde_json::json!({"root":v(root),"field":field}),
                    "authorizeRetained" => {
                        serde_json::json!({"root":v(root),"scope":v(scope),"field":field})
                    }
                    "authorizeRetainedDocument" => {
                        serde_json::json!({"scope":v(scope),"ops":[[v(root),[field]]]})
                    }
                    _ => return vec![],
                };
                values.push(value);
            }
        }
    }
    values
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    use proptest::prelude::*;
    if let Some(domain) = exhaustive_domain(function) {
        return Some(proptest::sample::select(domain).boxed());
    }
    let function = function.to_owned();
    if !matches!(
        function.as_str(),
        "retainedRequiredScope" | "authorizeRetained" | "authorizeRetainedDocument"
    ) {
        return None;
    }
    Some(
        (0usize..2, 0usize..3, 0usize..FIELDS.len(), 0usize..FIELDS.len(), 0usize..FIELDS.len())
            .prop_map(move |(root, scope, first, second, third)| {
                let variant = |kind| serde_json::json!({"kind":kind,"fields":{}});
                let root_name = ["query", "mutation"][root];
                let scope = variant(["read", "operate", "admin"][scope]);
                match function.as_str() {
                    "retainedRequiredScope" => serde_json::json!({"root":variant(root_name),"field":FIELDS[first]}),
                    "authorizeRetained" => serde_json::json!({"root":variant(root_name),"scope":scope,"field":FIELDS[first]}),
                    _ => serde_json::json!({"scope":scope,"ops":[[variant(root_name),[FIELDS[first],FIELDS[second]]],[variant(["mutation", "query"][root]),[FIELDS[third]]]]}),
                }
            }).boxed(),
    )
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "supersededRoots").then_some(1)
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    (function == "supersededRoots").then(|| vec![serde_json::json!({})])
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.RetainedScopePolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
