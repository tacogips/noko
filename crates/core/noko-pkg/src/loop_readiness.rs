//! Package-facing readiness checks for declared workflow loops.

use serde::{Deserialize, Serialize, de::IgnoredAny};

pub const LOOP_READINESS: &str = "LOOP_READINESS";
pub const LOOP_NOTIFICATION_PORTABILITY: &str = "LOOP_NOTIFICATION_PORTABILITY";

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Issue {
    pub code: &'static str,
    pub path: String,
    pub message: &'static str,
}

/// Readiness fields from the original authored workflow JSON. These include
/// declarations that are not retained in the workflow execution model.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkflowLoop {
    required: Option<bool>,
    evidence: Option<Evidence>,
    gates: Option<Vec<IgnoredAny>>,
    implementation_plan: Option<ImplementationPlan>,
    policies: Option<Policies>,
    notifications: Option<Notifications>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Evidence {
    required: Option<bool>,
    artifact_root_policy: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ImplementationPlan {
    required: Option<bool>,
    path_pattern: Option<String>,
}

#[derive(Debug, Deserialize)]
struct Policies {
    mutation: Option<Mutation>,
    process: Option<Process>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Mutation {
    allowed_write_roots: Option<Vec<String>>,
    scratch_root: Option<String>,
    commit: Option<String>,
    push: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Process {
    #[serde(alias = "nestedNoko")]
    nested_riela: Option<String>,
    nested_codex: Option<String>,
    allowed_backends: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
struct Notifications {
    channels: Option<Vec<Channel>>,
}

#[derive(Debug, Deserialize)]
struct Channel {
    #[serde(rename = "type")]
    kind: Option<String>,
}

/// Decode the loop declaration from workflow JSON already read by the caller.
/// Package callers should use the same pinned bytes as authorship validation.
pub fn decode_workflow_loop(
    workflow_json: &[u8],
) -> Result<Option<WorkflowLoop>, serde_json::Error> {
    #[derive(Deserialize)]
    struct Workflow {
        #[serde(rename = "loop")]
        loop_metadata: Option<WorkflowLoop>,
    }
    let workflow: Workflow = serde_json::from_slice(workflow_json)?;
    Ok(workflow.loop_metadata)
}

/// Report readiness issues that invalidate publication's readiness result.
/// Workflows with absent or optional loops have no enforced readiness issues.
pub fn loop_readiness_issues(metadata: Option<&WorkflowLoop>) -> Vec<Issue> {
    metadata
        .filter(|loop_metadata| loop_metadata.required == Some(true))
        .map(evaluate_loop_readiness)
        .unwrap_or_default()
}

/// Evaluate the checks even for an optional loop, for loop promotion advice.
pub fn evaluate_loop_readiness(metadata: &WorkflowLoop) -> Vec<Issue> {
    let mut issues = Vec::new();
    let mut check = |ready: bool, path: &str, message| {
        if !ready {
            issues.push(Issue {
                code: LOOP_READINESS,
                path: path.into(),
                message,
            });
        }
    };
    let evidence = metadata.evidence.as_ref();
    check(
        evidence.is_some_and(|value| value.required == Some(true)),
        "workflow.loop.evidence.required",
        "required loop packages must require evidence",
    );
    check(
        evidence.and_then(|value| value.artifact_root_policy.as_deref()) == Some("runtime-owned"),
        "workflow.loop.evidence.artifactRootPolicy",
        "required loop packages must use runtime-owned evidence",
    );
    check(
        nonempty(metadata.gates.as_deref()),
        "workflow.loop.gates",
        "required loop packages must declare at least one review gate",
    );
    let plan = metadata.implementation_plan.as_ref();
    check(
        plan.is_some_and(|value| value.required == Some(true)),
        "workflow.loop.implementationPlan.required",
        "required loop packages must require an implementation plan",
    );
    check(
        present(plan.and_then(|value| value.path_pattern.as_deref())),
        "workflow.loop.implementationPlan.pathPattern",
        "required loop packages must declare an implementation plan path pattern",
    );
    match metadata
        .policies
        .as_ref()
        .and_then(|policies| policies.mutation.as_ref())
    {
        None => check(
            false,
            "workflow.loop.policies.mutation",
            "required loop packages must declare mutation policy",
        ),
        Some(mutation) => {
            check(
                nonempty(mutation.allowed_write_roots.as_deref()),
                "workflow.loop.policies.mutation.allowedWriteRoots",
                "required loop packages must declare allowed write roots",
            );
            for (value, path, message) in [
                (
                    &mutation.scratch_root,
                    "workflow.loop.policies.mutation.scratchRoot",
                    "required loop packages must declare a scratch root",
                ),
                (
                    &mutation.commit,
                    "workflow.loop.policies.mutation.commit",
                    "required loop packages must declare commit policy",
                ),
                (
                    &mutation.push,
                    "workflow.loop.policies.mutation.push",
                    "required loop packages must declare push policy",
                ),
            ] {
                check(present(value.as_deref()), path, message);
            }
        }
    }
    match metadata
        .policies
        .as_ref()
        .and_then(|policies| policies.process.as_ref())
    {
        None => check(
            false,
            "workflow.loop.policies.process",
            "required loop packages must declare process policy",
        ),
        Some(process) => {
            check(
                present(process.nested_riela.as_deref()),
                "workflow.loop.policies.process.nestedRiela",
                "required loop packages must declare nested Riela policy",
            );
            check(
                present(process.nested_codex.as_deref()),
                "workflow.loop.policies.process.nestedCodex",
                "required loop packages must declare nested Codex policy",
            );
            check(
                nonempty(process.allowed_backends.as_deref()),
                "workflow.loop.policies.process.allowedBackends",
                "required loop packages must declare allowed backends",
            );
        }
    }
    issues
}

fn nonempty<T>(value: Option<&[T]>) -> bool {
    value.is_some_and(|value| !value.is_empty())
}

fn present(value: Option<&str>) -> bool {
    value.is_some_and(|value| !value.is_empty())
}

/// Report command notification channels as advisory portability warnings.
pub fn loop_notification_warnings(metadata: Option<&WorkflowLoop>) -> Vec<Issue> {
    metadata
        .and_then(|metadata| metadata.notifications.as_ref())
        .and_then(|notifications| notifications.channels.as_deref())
        .unwrap_or_default()
        .iter()
        .enumerate()
        .filter(|(_, channel)| channel.kind.as_deref() == Some("command"))
        .map(|(index, _)| Issue {
            code: LOOP_NOTIFICATION_PORTABILITY,
            path: format!("workflow.loop.notifications.channels[{index}]"),
            message: "command notification channels are not portable in packaged workflows; prefer webhook channels",
        })
        .collect()
}
