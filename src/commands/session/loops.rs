use super::Command;
use crate::{
    cli::exit::ExitStatus,
    composition::{Composition, session_store::LocalSessionStore},
};
use noko_loop::GateDecision;
use noko_session::{FailureKind, SessionId, SessionStore};
use std::path::Path;

mod promote_capture;

fn sorted(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

fn sort_evidence_steps(steps: &mut [serde_json::Value]) {
    // Sort keys inside each step only; the step array keeps execution order so
    // the CLI matches the GraphQL loopEvidence view.
    for step in steps.iter_mut() {
        step.sort_all_objects();
    }
}

pub(super) fn run(command: &Command, ctx: &Composition) -> Result<ExitStatus, String> {
    if command.action == "promote" {
        use crate::composition::execution::resolve;
        use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
        let reference = command.positional.first().ok_or("missing workflow")?;
        let scope = match command.value("scope") {
            None => WorkflowScope::Auto,
            Some("project") => WorkflowScope::Project,
            Some("user") => WorkflowScope::User,
            Some(_) => return Err("invalid scope".into()),
        };
        let reference = resolve::classify(
            reference,
            command.value("workflow-definition-dir").map(Path::new),
            &ctx.cwd,
        );
        let selected = resolve::resolve(reference, &ctx.cwd, &ctx.app_root, scope)
            .map_err(|e| e.to_string())?;
        let (_, bundle) = selected
            .catalog
            .load_resolved(&WorkflowQuery {
                scope: WorkflowScope::Auto,
                name: selected.name,
                origin_id: Some(selected.origin),
                include_deactivated: false,
            })
            .map_err(|e| e.to_string())?;
        let document = promote_capture::document(&selected.catalog, &selected.id, &bundle)?;
        let raw = document
            .authored_files
            .get("workflow.json")
            .ok_or("workflow source unavailable")?;
        let metadata = noko_pkg::loop_readiness::decode_workflow_loop(raw.as_bytes())
            .map_err(|e| e.to_string())?
            .ok_or("workflow defines no loop")?;
        let issues = noko_pkg::loop_readiness::evaluate_loop_readiness(&metadata);
        let warnings = noko_pkg::loop_readiness::loop_notification_warnings(Some(&metadata));
        println!(
            "{}",
            sorted(
                serde_json::json!({"ready": issues.is_empty(), "issues": issues, "warnings": warnings})
            )
        );
        return Ok(if issues.is_empty() {
            ExitStatus::Success
        } else {
            ExitStatus::Failure
        });
    }
    let store = LocalSessionStore::open(command.value("session-store").map(Path::new), ctx)
        .map_err(|e| e.to_string())?;
    match command.action.as_str() {
        "status" | "evidence" | "gates" => {
            let id = SessionId::new(
                command
                    .positional
                    .first()
                    .ok_or("missing session id")?
                    .clone(),
            )
            .map_err(|e| e.to_string())?;
            let mut snapshot = store.store.load(&id).map_err(|e| e.to_string())?;
            super::inspect::sort_snapshot_values(&mut snapshot);
            if command.action == "status" {
                println!(
                    "{}",
                    serde_json::to_string(&snapshot).map_err(|e| e.to_string())?
                );
                return Ok(ExitStatus::Success);
            }
            if command.action == "evidence" {
                let mut evidence = noko_loop::supporting::project_evidence(&snapshot, &[]);
                sort_evidence_steps(&mut evidence.steps);
                println!(
                    "{}",
                    serde_json::to_string(&evidence).map_err(|e| e.to_string())?
                );
                return Ok(ExitStatus::Success);
            }
            let policy = match super::gates::policy(&store, ctx, &snapshot) {
                Ok(policy) => policy,
                Err(error) if error == super::gates::POLICY_PENDING => {
                    println!(
                        "{}",
                        sorted(serde_json::json!({"status": "pending", "reason": error}))
                    );
                    return Ok(ExitStatus::Failure);
                }
                Err(error) => return Err(error),
            };
            let mut evidence = noko_loop::supporting::project_evidence(
                &snapshot,
                policy
                    .as_ref()
                    .map_or(&[], |p| p.evidence_requirements.as_slice()),
            );
            evidence.gates = super::gates::decisions(&store, &snapshot, policy.as_ref())?;
            if let Some(gate) = command.value("gate") {
                evidence.gates.retain(|result| result.gate_id == gate);
            }
            println!(
                "{}",
                serde_json::to_string(&evidence.gates).map_err(|e| e.to_string())?
            );
            if command.action == "gates" && command.options.contains_key("check") {
                if evidence.gates.iter().any(|gate| {
                    matches!(
                        gate.decision,
                        GateDecision::Rejected | GateDecision::NeedsWork
                    )
                }) {
                    return Ok(ExitStatus::LoopGate);
                }
                if policy.as_ref().is_none_or(|p| p.gates.is_empty()) {
                    return Ok(ExitStatus::NoEvidence);
                }
                if policy.as_ref().is_some_and(|p| {
                    p.gates
                        .iter()
                        .filter(|g| {
                            command
                                .value("gate")
                                .is_none_or(|requested| requested == g.id)
                        })
                        .any(|g| {
                            !evidence
                                .gates
                                .iter()
                                .any(|decision| decision.gate_id == g.id)
                        })
                }) {
                    eprintln!("gate decisions pending");
                    return Ok(ExitStatus::Failure);
                }
                if snapshot.failure_kind == Some(FailureKind::LoopNotConverging) {
                    return Ok(ExitStatus::LoopGate);
                }
            }
            Ok(ExitStatus::Success)
        }
        "list" | "history" | "stats" => {
            let mut entries = Vec::new();
            for snapshot in super::inspect::snapshots(&store)? {
                let policy = match super::gates::policy(&store, ctx, &snapshot) {
                    Ok(policy) => policy,
                    Err(error) if error == super::gates::POLICY_PENDING => {
                        eprintln!("{}: {error}", snapshot.session_id);
                        continue;
                    }
                    Err(error) => return Err(error),
                };
                if policy.as_ref().is_none_or(|p| p.gates.is_empty()) {
                    continue;
                }
                let gates = super::gates::decisions(&store, &snapshot, policy.as_ref())?;
                let workflow = command
                    .value("workflow")
                    .or_else(|| command.positional.first().map(String::as_str));
                if workflow.is_some_and(|v| v != snapshot.workflow_id.as_str()) {
                    continue;
                }
                let status = serde_json::to_value(snapshot.status).map_err(|e| e.to_string())?;
                if command
                    .value("status")
                    .is_some_and(|v| status.as_str() != Some(v))
                {
                    continue;
                }
                if command.value("gate-decision").is_some_and(|v| {
                    !gates.iter().any(|gate| {
                        serde_json::to_value(gate.decision)
                            .ok()
                            .and_then(|d| d.as_str().map(str::to_owned))
                            .as_deref()
                            == Some(v)
                    })
                }) {
                    continue;
                }
                let mut snapshot = snapshot;
                super::inspect::sort_snapshot_values(&mut snapshot);
                entries.push((snapshot, gates));
            }
            entries.sort_by_key(|(snapshot, _)| std::cmp::Reverse(snapshot.created_at));
            let limit = command
                .value("limit")
                .map(str::parse::<usize>)
                .transpose()
                .map_err(|e| e.to_string())?
                .unwrap_or(50);
            entries.truncate(limit);
            if command.action == "stats" {
                println!(
                    "{}",
                    sorted(
                        serde_json::json!({"sessions": entries.len(), "gates": entries.iter().map(|(_, gates)| gates.len()).sum::<usize>()})
                    )
                );
            } else if command.value("output") == Some("table") {
                println!("SESSION\tWORKFLOW\tSTATUS\tGATES");
                for (snapshot, gates) in &entries {
                    println!(
                        "{}\t{}\t{:?}\t{}",
                        snapshot.session_id,
                        snapshot.workflow_id,
                        snapshot.status,
                        gates.len()
                    );
                }
            } else if matches!(command.action.as_str(), "list" | "history")
                && command.value("output") == Some("json")
            {
                let sessions: Vec<_> = entries.iter().map(|(snapshot, gates)| {
                    let count = |decision| gates.iter().filter(|gate| gate.decision == decision).count();
                    serde_json::json!({
                        "sessionId": snapshot.session_id,
                        "workflowId": snapshot.workflow_id,
                        "sessionStatus": snapshot.status,
                        "createdAt": snapshot.created_at,
                        "updatedAt": snapshot.updated_at,
                        "gateOutcomes": gates,
                        "gateSummary": {
                            "accepted": count(GateDecision::Accepted),
                            "rejected": count(GateDecision::Rejected),
                            "needsWork": count(GateDecision::NeedsWork),
                            "skipped": count(GateDecision::Skipped)
                        },
                        "blockingFindingCount": gates.iter().map(|gate| gate.blocking_findings.len()).sum::<usize>()
                    })
                }).collect();
                println!("{}", sorted(serde_json::json!({"sessions": sessions})));
            } else {
                println!(
                    "{}",
                    serde_json::to_string(&entries).map_err(|e| e.to_string())?
                );
            }
            Ok(ExitStatus::Success)
        }
        "baseline" | "baseline set" | "baseline show" | "baseline clear" | "regress" | "diff"
        | "findings" => super::baseline::run(command, &store),
        _ => Err(format!("loop {} is not yet available", command.action)),
    }
}

#[cfg(test)]
mod tests {
    use super::sort_evidence_steps;
    use serde_json::json;

    #[test]
    fn evidence_steps_keep_feature_off_bytes_and_order() {
        let mut steps = vec![
            json!({"stepId": "a", "executionId": "z", "status": "completed"}),
            json!({"stepId": "z", "executionId": "a", "status": "completed"}),
        ];
        sort_evidence_steps(&mut steps);
        assert_eq!(
            serde_json::to_string(&steps).unwrap(),
            r#"[{"executionId":"a","status":"completed","stepId":"z"},{"executionId":"z","status":"completed","stepId":"a"}]"#
        );
    }
}
