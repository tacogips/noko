//! Inputs for server authorization and sandbox admission.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const FIELDS: &[&str] = &[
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
    "__schema",
    "__type",
    "__typename",
    "unknown",
];

fn state_id(n: u16) -> Value {
    json!({"s":{"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":[],"revokedCreds":[]},"id":format!("item{n}")})
}
fn credential(n: u16) -> Value {
    json!({"s":{"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":[],"revokedCreds":[]},"cred":format!("cred{n}")})
}
fn user(n: u16) -> Value {
    json!({"s":{"ceremonies":[],"deviceCodes":[],"sessions":[],"revokedUsers":[],"revokedCreds":[]},"user":format!("user{n}")})
}
fn revoked_user(n: u16) -> Value {
    let mut value = user(n);
    value["s"]["revokedUsers"] = json!([format!("user{n}")]);
    value
}
fn policy(case: u8, n: u16) -> Value {
    let mut p = json!({"p":{"readPaths":[],"writePaths":[],"credentialPaths":[],"workingDir":[format!("work{n}")],"reservedPaths":[],"controlSocket":["app","control.sock"],"operatorPath":["app","operator"],"apiAuthPath":["app","api-auth"],"webAuthPath":["home",".noko","web-auth"],"environment":[]}});
    match case % 8 {
        1 => p["p"]["workingDir"] = json!(["app"]),
        2 => p["p"]["workingDir"] = json!(["home", ".noko"]),
        3 => {
            p["p"]["reservedPaths"] = json!([["app", "plugin", "plugin-api.sock"]]);
            p["p"]["readPaths"] = json!([["app", "plugin"]]);
        }
        4 => {
            p["p"]["writePaths"] = json!([["data"]]);
            p["p"]["credentialPaths"] = json!([["data"]]);
        }
        5 => p["p"]["environment"] = json!(["LD_PRELOAD"]),
        6 => p["p"]["environment"] = json!(["DYLD_INSERT_LIBRARIES"]),
        7 => p["p"]["environment"] = json!(["SAFE_KEY"]),
        _ => {}
    }
    p
}
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "tierRank" {
        return ["read", "write", "admin"]
            .into_iter()
            .map(|tier| json!({"tier":{"kind":tier,"fields":{}}}))
            .collect();
    }
    match function {
        "overlaps" => vec![json!({"a":[],"b":[]}), json!({"a":["a"],"b":["a","child"]}), json!({"a":["a","child"],"b":["a"]}), json!({"a":["p1"],"b":["p10"]}), json!({"a":["p10"],"b":["p1"]}), json!({"a":["a"],"b":["b"]})],
        "beginDevice" => vec![state_id(0),state_id(u16::MAX)],
        "revokeCredential" => vec![credential(0), credential(u16::MAX)],
        "revokeUser" => vec![user(0), user(u16::MAX), revoked_user(0)],
        "validateSandboxPolicy" => (0..8).map(|case| policy(case, 0)).collect(),
        "scopeAllows" => ["read", "operate", "admin"]
            .iter()
            .flat_map(|a| {
                ["read", "operate", "admin"]
                    .iter()
                    .map(move |b| json!({"granted":variant(a),"required":variant(b)}))
            })
            .collect(),
        "containerRuntimeAdmitted" => ["docker", "podman", "appleContainer"]
            .iter()
            .flat_map(|rt| {
                ["macos", "linux", "other"].iter().flat_map(move |os| {
                    [false, true]
                        .iter()
                        .map(move |a| json!({"rt":variant(rt),"os":variant(os),"appleAdmitted":a}))
                })
            })
            .collect(),
        "mountlessAdmitted" => ["docker", "podman", "appleContainer"]
            .iter()
            .flat_map(|rt| {
                ["macos", "linux", "other"].iter().flat_map(move |os| {
                    ["0", "1"].iter().flat_map(move |binds| {
                        [false, true].iter().map(move |ipc| {
                            json!({"rt":variant(rt),"os":variant(os),"hostBinds":binds,"pluginIpc":ipc})
                        })
                    })
                })
            })
            .collect(),
        "authorizeDocument" => vec![json!({"granted":variant("read"),"ops":[]}), json!({"granted":variant("admin"),"ops":[[variant("mutation"),["enablePlugin"]]]})],
        "authorizeField" => ["read", "operate", "admin"].iter().flat_map(|granted| ["query", "mutation"].iter().flat_map(move |root| FIELDS.iter().map(move |field| json!({"granted":variant(granted),"root":variant(root),"field":field})))).collect(),
        "requiredScope" => FIELDS.iter().flat_map(|field| ["query", "mutation"].iter().map(move |root| json!({"root":variant(root),"field":field}))).collect(),
        "safeEnvironment" => ["SAFE", "LD_PRELOAD", "DYLD_X", "PATH", "NOKO_X", "", "lower"].iter().map(|key| json!({"key":key})).collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "tierRank" {
        return Some(proptest::sample::select(boundaries(function)).boxed());
    }
    match function {
        "overlaps" => Some((0u16..1000, 0u16..1000, any::<bool>(), any::<bool>()).prop_map(|(a,b,shared,reverse)| {
            let first = format!("p{a}");
            let second = if shared { first.clone() } else { format!("q{b}") };
            if reverse {
                json!({"a":[second, "child"], "b":[first]})
            } else {
                json!({"a":[first], "b":[second, "child"]})
            }
        }).boxed()),
        "beginDevice" => Some(any::<u16>().prop_map(state_id).boxed()),
        "revokeCredential" => Some(any::<u16>().prop_map(credential).boxed()),
        "revokeUser" => Some((any::<u16>(), any::<bool>()).prop_map(|(n, revoked)| if revoked { revoked_user(n) } else { user(n) }).boxed()),
        "validateSandboxPolicy" => Some((0u8..8, any::<u16>()).prop_map(|(case, n)| policy(case, n)).boxed()),
        "scopeAllows" | "containerRuntimeAdmitted" | "mountlessAdmitted" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "authorizeDocument" => Some((0usize..3, any::<bool>(), prop_oneof![4 => proptest::sample::select(FIELDS.to_vec()).prop_map(str::to_owned), 1 => "[a-zA-Z_][a-zA-Z0-9_]{0,24}".prop_map(|s| s)]).prop_map(|(scope,mutation,field)| json!({"granted":variant(["read","operate","admin"][scope]),"ops":[[variant(if mutation {"mutation"} else {"query"}),[field]]]})).boxed()),
        "authorizeField" => Some((0usize..3, any::<bool>(), prop_oneof![4 => proptest::sample::select(FIELDS.to_vec()).prop_map(str::to_owned), 1 => "[a-zA-Z_][a-zA-Z0-9_]{0,24}".prop_map(|s| s)]).prop_map(|(scope,mutation,field)| json!({"granted":variant(["read","operate","admin"][scope]),"root":variant(if mutation {"mutation"} else {"query"}),"field":field})).boxed()),
        "requiredScope" => Some((any::<bool>(), prop_oneof![4 => proptest::sample::select(FIELDS.to_vec()).prop_map(str::to_owned), 1 => "[a-zA-Z_][a-zA-Z0-9_]{0,24}".prop_map(|s| s)]).prop_map(|(mutation,field)| json!({"root":variant(if mutation {"mutation"} else {"query"}),"field":field})).boxed()),
        "safeEnvironment" => Some(prop_oneof![3 => proptest::sample::select(vec!["SAFE", "LD_PRELOAD", "DYLD_X", "PATH", "NOKO_X"]).prop_map(str::to_owned), 1 => "[A-Za-z_][A-Za-z0-9_]{0,30}".prop_map(|s| s)].prop_map(|key| json!({"key": key})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "tierRank" => Some(3),
        "scopeAllows" => Some(9),
        "containerRuntimeAdmitted" => Some(18),
        "mountlessAdmitted" => Some(36),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.ServerAuthSandbox",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
