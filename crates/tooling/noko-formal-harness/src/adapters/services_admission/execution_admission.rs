use crate::adapter::{AdapterEntry, AdapterKind};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.ExecutionAdmission",
        function: "canonical",
        kind: AdapterKind::Direct { call: canonical },
    },
    AdapterEntry {
        module: "Services.ExecutionAdmission",
        function: "validInput",
        kind: AdapterKind::Direct { call: valid_input },
    },
    AdapterEntry {
        module: "Services.ExecutionAdmission",
        function: "recover",
        kind: AdapterKind::Relational {
            call: recover,
            relation: recovery_relation,
            why: "The production legacy branch trusts the stored workflow value without comparing the model witness; nonlegacy recovery compares the same fields.",
        },
    },
    AdapterEntry {
        module: "Services.ExecutionAdmission",
        function: "totalStepLimit",
        kind: AdapterKind::Relational {
            call: total_limit,
            relation: same_limit,
            why: "The harness computes the model arithmetic before submitting the limit as an exhausted-budget extension; the arithmetic is not Rust-verified, and Rust only verifies the stored admission and recovery witness round-trip.",
        },
    },
];

fn nat(v: &serde_json::Value) -> Result<u64, crate::adapter::AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| crate::adapter::AdapterError::Decode(e.to_string()))
}
fn opt_nat(v: &serde_json::Value) -> Result<Option<u64>, crate::adapter::AdapterError> {
    if v.is_null() {
        Ok(None)
    } else {
        nat(v).map(Some)
    }
}
fn marker(v: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    Ok(serde_json::json!({"version":1,"input":opt_nat(&v["input"])?,"trusted":nat(&v["trusted"])?}))
}
fn stored(
    v: &serde_json::Value,
) -> Result<Option<serde_json::Value>, crate::adapter::AdapterError> {
    if v.is_null() {
        return Ok(None);
    }
    let m = marker(&v["marker"])?;
    Ok(Some(
        serde_json::json!({"version":1,"input":m["input"],"trusted":m["trusted"],"effective":nat(&v["effective"])?,"maxSteps":opt_nat(&v["maxSteps"])?}),
    ))
}
fn canonical(v: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    let result = noko_graphql::formal_hooks::loop_admission(
        opt_nat(&v["marker"]["input"])?,
        nat(&v["marker"]["trusted"])?,
        opt_nat(&v["maxSteps"])?,
    );
    Ok(
        serde_json::json!({"marker":v["marker"],"effective":result["effective"].as_u64().ok_or_else(|| crate::adapter::AdapterError::Decode("effective".into()))?.to_string(),"maxSteps":v["maxSteps"]}),
    )
}
fn valid_input(v: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    let input = opt_nat(&v["input"])?;
    let m = serde_json::json!({"version":1,"input":input,"trusted":1});
    let admission = noko_graphql::formal_hooks::loop_admission(input, 1, None);
    let metadata = serde_json::json!({"_nokoLoopOverrideVersion":m});
    let witness = serde_json::json!({"loopOverride":m,"maxLoopIterations":input.unwrap_or(1)});
    Ok(serde_json::json!(
        noko_graphql::formal_hooks::recover_loop_iterations(
            &metadata,
            &witness,
            1,
            None,
            Some(&admission)
        )
        .is_some()
    ))
}
fn recover(v: &serde_json::Value) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    let top = if v["marker"].is_null() {
        None
    } else {
        Some(marker(&v["marker"])?)
    };
    let config = if v["witness"].is_null() {
        None
    } else {
        Some(marker(&v["witness"])?)
    };
    let mut metadata = serde_json::json!({});
    if let Some(top) = top {
        metadata["_nokoLoopOverrideVersion"] = top;
    }
    let mut witness = serde_json::json!({"maxLoopIterations":nat(&v["witnessEffective"])?});
    if let Some(config) = config {
        witness["loopOverride"] = config;
    }
    let admission = stored(&v["stored"])?;
    let result = noko_graphql::formal_hooks::recover_loop_iterations(
        &metadata,
        &witness,
        nat(&v["trusted"])?,
        opt_nat(&v["maxSteps"])?,
        admission.as_ref(),
    );
    Ok(serde_json::json!(result.map(|v| v.to_string())))
}
fn recovery_relation(
    args: &serde_json::Value,
    actual: &serde_json::Value,
    expected: &serde_json::Value,
) -> bool {
    if args["marker"].is_null()
        && args["witness"].is_null()
        && args["stored"].is_null()
        && args["witnessEffective"] != args["trusted"]
    {
        actual == &args["trusted"] && expected.is_null()
    } else {
        actual == expected
    }
}

fn total_limit(
    args: &serde_json::Value,
) -> Result<serde_json::Value, crate::adapter::AdapterError> {
    use crate::adapter::AdapterError;
    use chrono::{TimeZone, Utc};
    use noko_session::{FailureKind, SessionId, SessionSnapshot, SessionStatus};
    use noko_store_sqlite::{SqliteStore, schema};
    use noko_workflow::model::{StepId, WorkflowId};
    use serde_json::json;
    let nat = |value: &serde_json::Value| {
        value
            .as_str()
            .and_then(|s| s.parse::<u64>().ok())
            .ok_or_else(|| AdapterError::Decode("natural".into()))
    };
    let nodes = nat(&args["nodeCount"])?;
    let allowance = nat(&args["recoveredLoopAllowance"])?;
    let limit = if args["explicit"].is_null() {
        nodes
            .checked_add(allowance)
            .ok_or_else(|| AdapterError::Domain("overflow".into()))?
    } else {
        nat(&args["explicit"])?
    };
    if limit == 0 {
        return Err(AdapterError::Domain(
            "extension requires a positive limit".into(),
        ));
    }
    let root = tempfile::TempDir::new().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root_path = root
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let store = SqliteStore::from_database(
        schema::open(&root_path).map_err(|e| AdapterError::Rust(e.to_string()))?,
    );
    let id = SessionId::new("formal-budget").map_err(|e| AdapterError::Rust(e.to_string()))?;
    let time = Utc
        .timestamp_opt(1, 0)
        .single()
        .ok_or_else(|| AdapterError::Domain("timestamp".into()))?;
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").map_err(|e| AdapterError::Rust(e.to_string()))?,
        status: SessionStatus::Failed,
        failure_kind: Some(FailureKind::MaxStepsExceeded),
        current_step_id: Some(StepId::new("step").map_err(|e| AdapterError::Rust(e.to_string()))?),
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({"_nokoRecoveryWitness":{"maxSteps":null}}),
    };
    store
        .create_owned_snapshot_with_admission(
            &snapshot,
            "owner",
            "workflow",
            &json!({"maxSteps":null}),
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    store
        .extend_exhausted_step_budget(&id, "owner", &snapshot, limit)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let stored = store
        .load_owned_snapshot_with_admission(&id, "owner")
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .ok_or_else(|| AdapterError::Rust("missing snapshot".into()))?;
    let observed = stored
        .admission
        .as_ref()
        .and_then(|v| v.get("maxSteps"))
        .and_then(serde_json::Value::as_u64)
        .ok_or_else(|| AdapterError::Rust("missing admitted limit".into()))?;
    if stored
        .snapshot
        .metadata
        .pointer("/_nokoRecoveryWitness/maxSteps")
        .and_then(serde_json::Value::as_u64)
        != Some(observed)
    {
        return Err(AdapterError::Rust("witness mismatch".into()));
    }
    Ok(json!(observed.to_string()))
}
fn same_limit(
    _: &serde_json::Value,
    actual: &serde_json::Value,
    expected: &serde_json::Value,
) -> bool {
    actual == expected
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn budget_fixture_round_trip() {
        let args = serde_json::json!({"explicit":"4","nodeCount":"2","recoveredLoopAllowance":"3"});
        assert_eq!(total_limit(&args), Ok(serde_json::json!("4")));
    }
}
