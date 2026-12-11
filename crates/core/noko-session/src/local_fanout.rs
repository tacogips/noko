//! Durable local fanout journal contract shared by planner and claimed stores.
use crate::{ExecutionId, FailureKind, NestedReservation, StoreError};
use noko_workflow::fanout::FanoutFailurePolicy;
use noko_workflow::model::{StepId, WorkflowId};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A single ordered, immutable local branch and its concrete reservation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalFanoutBranch {
    pub index: usize,
    pub item: Value,
    pub reservation: NestedReservation,
}

/// Complete pinned plan for one running parent execution.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalFanoutWave {
    pub execution: ExecutionId,
    pub group: String,
    pub join: StepId,
    /// Authored local branch entry, pinned before admission.
    pub entry: StepId,
    /// Exact accepted input from which this wave was selected.
    pub input: Value,
    pub context: Option<Value>,
    /// Authored failure policy, pinned with the wave for recovery.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure_policy: Option<FanoutFailurePolicy>,
    /// Effective concurrency pinned at publication; old journals default to serial execution.
    #[serde(default = "default_concurrency")]
    pub concurrency: usize,
    pub branches: Vec<LocalFanoutBranch>,
}

fn default_concurrency() -> usize {
    1
}

/// Immutable terminal result recorded before a branch can be joined.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LocalFanoutReceipt {
    pub status: LocalFanoutStatus,
    pub output: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure_kind: Option<FailureKind>,
    /// Branch identifiers whose terminal results prevent this branch from running.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub blocked_by: Vec<String>,
}

/// Terminal result kinds supported by local fanout.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LocalFanoutStatus {
    Completed,
    Failed,
    Cancelled,
    Skipped,
}

/// Immutable identity and entry point of an external callee.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PinnedCallee {
    pub workflow_id: WorkflowId,
    pub definition_digest: String,
    pub authority: String,
    pub entry_step_id: StepId,
}

/// Maximum number of external callee transitions in a dispatch chain.
pub const MAX_EXTERNAL_DEPTH: u32 = 4;

/// Maximum number of nested callees reached through cross-workflow transitions.
/// Cycles are allowed up to this bound, as in Riela.
pub const MAX_CROSS_WORKFLOW_DEPTH: u32 = 8;

/// Group identity of the single-branch wave that carries a cross-workflow call.
pub const CROSS_WORKFLOW_GROUP: &str = "cross-workflow";

/// Child session metadata flag marking a cross-workflow callee.
pub const CROSS_WORKFLOW_CALLEE_KEY: &str = "crossWorkflowCallee";

/// Child session metadata flag marking a local fanout branch inside a
/// cross-workflow callee, whose attempts authenticate under the callee pin.
pub const CROSS_WORKFLOW_BRANCH_KEY: &str = "crossWorkflowCalleeBranch";

/// Recovery reason of a cross-workflow call whose callee has an attempt without a
/// proven settlement.
pub const UNSETTLED_CALLEE_RECOVERY_REASON: &str = "cross_workflow_child_unsettled_attempt";

/// Whether monitored attempts of this session record the pinned callee identity.
#[must_use]
pub fn records_callee_route(metadata: &serde_json::Value) -> bool {
    [CROSS_WORKFLOW_CALLEE_KEY, CROSS_WORKFLOW_BRANCH_KEY]
        .into_iter()
        .any(|key| metadata.get(key) == Some(&serde_json::Value::Bool(true)))
}

/// Route identity recorded for a monitored step of a pinned cross-workflow callee.
#[must_use]
pub fn pinned_callee_route_identity(definition_digest: &str) -> String {
    format!("noko:pinned-callee:v1:{definition_digest}")
}

fn default_external_depth() -> u32 {
    1
}

fn is_default_external_depth(depth: &u32) -> bool {
    *depth == 1
}

/// Immutable v2 dispatch metadata pinned for one branch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LocalFanoutDispatch {
    pub group_id: String,
    pub index: usize,
    pub dispatch_version: u32,
    pub branch_id: String,
    pub depends_on: Vec<String>,
    pub pre_completed_depends_on: Vec<String>,
    pub completed_branch_ids_digest: Option<String>,
    pub item_variable: Option<String>,
    pub variables_digest: String,
    pub step_outputs: Vec<PinnedStepOutput>,
    pub declaration_digest: String,
    /// Authored shared-workspace mode, pinned with the dispatch for join replay.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub shared_workspace: bool,
    /// The wave is a cross-workflow call: the callee output maps back to the
    /// caller resume step instead of a fanout join envelope.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub cross_workflow: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub callee: Option<PinnedCallee>,
    /// External dispatch depth; legacy v2 metadata omits this at depth one.
    #[serde(
        default = "default_external_depth",
        skip_serializing_if = "is_default_external_depth"
    )]
    pub depth: u32,
    /// Canonical SHA-256 digest of the parent dispatch's pinned callee chain.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_pin_digest: Option<String>,
}

/// Digest and size of a selected accepted step output, without its value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PinnedStepOutput {
    pub step_id: StepId,
    pub execution_id: ExecutionId,
    pub sha256: String,
    pub bytes: usize,
}

impl LocalFanoutDispatch {
    /// Serialize this dispatch into reservation metadata.
    #[must_use]
    pub fn to_metadata(&self) -> Value {
        serde_json::to_value(self).expect("dispatch metadata contains only JSON values")
    }

    /// Parse v2 dispatch metadata, rejecting malformed or unsupported versions.
    pub fn from_metadata(value: &Value) -> Result<Self, StoreError> {
        let dispatch: Self =
            serde_json::from_value(value.clone()).map_err(|_| StoreError::InvocationConflict)?;
        // External fanout keeps its own bound; a local wave may run inside a
        // cross-workflow callee and therefore inherits that deeper bound.
        let maximum = if dispatch.callee.is_some() && !dispatch.cross_workflow {
            MAX_EXTERNAL_DEPTH
        } else {
            MAX_CROSS_WORKFLOW_DEPTH
        };
        if dispatch.dispatch_version != 2
            || (dispatch.cross_workflow && dispatch.callee.is_none())
            || !(1..=maximum).contains(&dispatch.depth)
            || (dispatch.depth == 1 && dispatch.parent_pin_digest.is_some())
            || (dispatch.depth > 1 && dispatch.parent_pin_digest.is_none())
            || dispatch.parent_pin_digest.as_ref().is_some_and(|digest| {
                digest.len() != 64
                    || !digest
                        .bytes()
                        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
            })
            || dispatch.callee.as_ref().is_some_and(|callee| {
                callee.authority.is_empty()
                    || callee.definition_digest.len() != 64
                    || !callee
                        .definition_digest
                        .bytes()
                        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
            })
        {
            return Err(StoreError::InvocationConflict);
        }
        Ok(dispatch)
    }
}

/// Serialize the callee identity and branch endpoints for journal hashing.
pub fn callee_journal_bytes(
    callee: Option<&PinnedCallee>,
    entry: &StepId,
    join: &StepId,
) -> Result<Vec<u8>, StoreError> {
    let Some(callee) = callee else {
        return serde_json::to_vec(&(entry, join))
            .map_err(|error| StoreError::Backend(error.to_string()));
    };
    if callee.entry_step_id != *entry {
        return Err(StoreError::InvocationConflict);
    }
    let mut canonical = serde_json::json!({
        "calleeWorkflowId": callee.workflow_id,
        "definitionDigest": callee.definition_digest,
        "authority": callee.authority,
        "entryStepId": callee.entry_step_id,
        "joinStepId": join,
    });
    canonical.sort_all_objects();
    serde_json::to_vec(&canonical).map_err(|error| StoreError::Backend(error.to_string()))
}

/// Hash canonical JSON bytes with SHA-256, using sorted object keys recursively.
#[must_use]
pub fn dispatch_digest(value: &Value) -> String {
    let mut canonical = value.clone();
    canonical.sort_all_objects();
    let bytes = serde_json::to_vec(&canonical).expect("JSON values always serialize");
    ring::digest::digest(&ring::digest::SHA256, &bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn receipts_round_trip_and_accept_legacy() {
        let legacy = json!({"status":"completed", "output":null});
        let receipt: LocalFanoutReceipt = serde_json::from_value(legacy.clone()).unwrap();
        assert!(receipt.blocked_by.is_empty());
        assert_eq!(serde_json::to_value(&receipt).unwrap(), legacy);
        let skipped = LocalFanoutReceipt {
            status: LocalFanoutStatus::Skipped,
            output: None,
            failure_kind: None,
            blocked_by: vec!["a".into()],
        };
        let json = serde_json::to_value(&skipped).unwrap();
        assert_eq!(json["status"], "skipped");
        assert_eq!(
            serde_json::from_value::<LocalFanoutReceipt>(json).unwrap(),
            skipped
        );
        assert!(
            serde_json::from_value::<LocalFanoutReceipt>(
                json!({"status":"skipped", "output":null, "extra":true})
            )
            .is_err()
        );
    }

    #[test]
    fn dispatch_round_trip_and_version_validation() {
        let metadata = json!({"groupId":"g", "index":0, "dispatchVersion":2, "branchId":"b", "dependsOn":["a"], "preCompletedDependsOn":[], "completedBranchIdsDigest":null, "itemVariable":null, "variablesDigest":"v", "stepOutputs":[], "declarationDigest":"d"});
        let dispatch = LocalFanoutDispatch::from_metadata(&metadata).unwrap();
        assert_eq!(dispatch.to_metadata(), metadata);
        assert_eq!(
            serde_json::to_vec(&dispatch.to_metadata()).unwrap(),
            serde_json::to_vec(&metadata).unwrap()
        );
        let mut invalid = metadata;
        invalid["dispatchVersion"] = json!(1);
        assert!(matches!(
            LocalFanoutDispatch::from_metadata(&invalid),
            Err(StoreError::InvocationConflict)
        ));
        invalid["dispatchVersion"] = json!(2);
        invalid["extra"] = json!(true);
        assert!(matches!(
            LocalFanoutDispatch::from_metadata(&invalid),
            Err(StoreError::InvocationConflict)
        ));
    }

    #[test]
    fn pinned_callee_round_trip_and_validation() {
        let mut metadata = json!({"groupId":"g", "index":0, "dispatchVersion":2, "branchId":"b", "dependsOn":[], "preCompletedDependsOn":[], "completedBranchIdsDigest":null, "itemVariable":null, "variablesDigest":"v", "stepOutputs":[], "declarationDigest":"d", "callee":{"workflowId":"callee", "definitionDigest":"a".repeat(64), "authority":"owner", "entryStepId":"entry"}});
        let dispatch = LocalFanoutDispatch::from_metadata(&metadata).unwrap();
        assert_eq!(dispatch.to_metadata(), metadata);
        for digest in ["", "a", &"A".repeat(64), &"g".repeat(64)] {
            metadata["callee"]["definitionDigest"] = json!(digest);
            assert!(matches!(
                LocalFanoutDispatch::from_metadata(&metadata),
                Err(StoreError::InvocationConflict)
            ));
        }
        metadata["callee"]["definitionDigest"] = json!("a".repeat(64));
        metadata["callee"]["unknown"] = json!(true);
        assert!(matches!(
            LocalFanoutDispatch::from_metadata(&metadata),
            Err(StoreError::InvocationConflict)
        ));
        metadata["callee"]
            .as_object_mut()
            .unwrap()
            .remove("unknown");
        metadata["callee"]
            .as_object_mut()
            .unwrap()
            .remove("entryStepId");
        assert!(matches!(
            LocalFanoutDispatch::from_metadata(&metadata),
            Err(StoreError::InvocationConflict)
        ));
        metadata["callee"]["entryStepId"] = json!("entry");
        metadata["callee"]["authority"] = json!("");
        assert!(matches!(
            LocalFanoutDispatch::from_metadata(&metadata),
            Err(StoreError::InvocationConflict)
        ));
    }

    #[test]
    fn dispatch_depth_defaults_and_validates_parent_pin_digest() {
        let metadata = json!({"groupId":"g", "index":0, "dispatchVersion":2, "branchId":"b", "dependsOn":[], "preCompletedDependsOn":[], "completedBranchIdsDigest":null, "itemVariable":null, "variablesDigest":"v", "stepOutputs":[], "declarationDigest":"d"});
        let legacy = LocalFanoutDispatch::from_metadata(&metadata).unwrap();
        assert_eq!(legacy.depth, 1);
        assert_eq!(legacy.to_metadata(), metadata);
        let mut nested = metadata;
        nested["depth"] = json!(2);
        assert!(LocalFanoutDispatch::from_metadata(&nested).is_err());
        nested["parentPinDigest"] = json!("a".repeat(64));
        assert_eq!(
            LocalFanoutDispatch::from_metadata(&nested)
                .unwrap()
                .to_metadata(),
            nested
        );
        // A local wave may run inside a cross-workflow callee.
        nested["depth"] = json!(MAX_CROSS_WORKFLOW_DEPTH + 1);
        assert!(LocalFanoutDispatch::from_metadata(&nested).is_err());
        nested["depth"] = json!(MAX_EXTERNAL_DEPTH + 1);
        assert!(LocalFanoutDispatch::from_metadata(&nested).is_ok());
        nested["callee"] = json!({"workflowId":"w", "definitionDigest":"a".repeat(64), "authority":"o", "entryStepId":"e"});
        assert!(LocalFanoutDispatch::from_metadata(&nested).is_err());
        nested["crossWorkflow"] = json!(true);
        assert!(
            LocalFanoutDispatch::from_metadata(&nested)
                .unwrap()
                .cross_workflow
        );
        nested.as_object_mut().unwrap().remove("callee");
        assert!(LocalFanoutDispatch::from_metadata(&nested).is_err());
        nested.as_object_mut().unwrap().remove("crossWorkflow");
        nested["depth"] = json!(2);
        nested["parentPinDigest"] = json!("A".repeat(64));
        assert!(LocalFanoutDispatch::from_metadata(&nested).is_err());
    }

    #[test]
    fn callee_journal_preserves_legacy_and_canonicalizes_pinned_identity() {
        let entry = StepId::new("entry").unwrap();
        let join = StepId::new("join").unwrap();
        assert_eq!(
            callee_journal_bytes(None, &entry, &join).unwrap(),
            serde_json::to_vec(&(&entry, &join)).unwrap()
        );
        let callee = PinnedCallee {
            workflow_id: WorkflowId::new("callee").unwrap(),
            definition_digest: "a".repeat(64),
            authority: "owner".into(),
            entry_step_id: entry.clone(),
        };
        let expected = format!(
            r#"{{"authority":"owner","calleeWorkflowId":"callee","definitionDigest":"{}","entryStepId":"entry","joinStepId":"join"}}"#,
            "a".repeat(64)
        );
        assert_eq!(
            callee_journal_bytes(Some(&callee), &entry, &join).unwrap(),
            expected.as_bytes()
        );
        assert!(matches!(
            callee_journal_bytes(Some(&callee), &join, &join),
            Err(StoreError::InvocationConflict)
        ));
    }

    #[test]
    fn digest_is_canonical_and_sha256() {
        assert_eq!(
            dispatch_digest(&json!({"b": 2, "a": 1})),
            "43258cff783fe7036d8a43033f830adfc60ec037382473548ac742b888292777"
        );
    }

    #[test]
    fn digest_renders_floats_as_shortest_roundtrip_text() {
        // Defect P2: REAL-to-text rendering must not depend on a SQLite build; Rust
        // renders the shortest round-trip form, so the digest bytes are stable.
        for (value, text) in [
            (0.1_f64, "0.1"),
            (1e21_f64, "1e+21"),
            (1.000_000_000_000_000_2_f64, "1.0000000000000002"),
        ] {
            let json_value = json!({ "v": value });
            let expected = format!("{{\"v\":{text}}}");
            assert_eq!(serde_json::to_string(&json_value).expect("json"), expected);
            let digest: String = ring::digest::digest(&ring::digest::SHA256, expected.as_bytes())
                .as_ref()
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect();
            assert_eq!(dispatch_digest(&json_value), digest);
        }
    }
}
