//! Transactional local handover operations.
use crate::{
    cli::exit::ExitStatus,
    composition::{Composition, session_store::LocalSessionStore},
};
use noko_sqlitex::turso::params;
use noko_work::{
    ids::{DecisionId, HandoverId, TaskId},
    records::{Decision, DecisionKind, DecisionProducer},
    task::HandoverSinkKind,
    workstore::{handover, request},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

fn transaction<T>(
    ctx: &Composition,
    root: &Path,
    op: impl FnOnce(&noko_store_sqlite::Tx<'_>) -> Result<T, String>,
) -> Result<T, String> {
    if noko_work::workstore::open_read_only(root)
        .map_err(|e| e.to_string())?
        .is_none()
    {
        return Err("work store not found".into());
    }
    let store = LocalSessionStore::open(ctx).map_err(|e| e.to_string())?;
    let mut failure = None;
    store
        .store
        .immediate_transaction(|tx| match op(tx) {
            Ok(value) => Ok(value),
            Err(error) => {
                failure = Some(error);
                Err(noko_session::StoreError::Backend(
                    "task transition failed".into(),
                ))
            }
        })
        .map_err(|e| failure.unwrap_or_else(|| e.to_string()))
}
fn result<T: serde::Serialize>(value: Result<T, String>) -> ExitStatus {
    match value {
        Ok(value) => match serde_json::to_string(&value) {
            Ok(value) => {
                println!("{value}");
                ExitStatus::Success
            }
            Err(e) => {
                eprintln!("{e}");
                ExitStatus::Failure
            }
        },
        Err(e) => {
            eprintln!("{e}");
            ExitStatus::Failure
        }
    }
}
pub(super) fn handover(
    ctx: &Composition,
    root: &Path,
    id: &str,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
    requested_sinks: &[String],
) -> ExitStatus {
    let output = (|| {
        let sinks = requested_sinks
            .iter()
            .map(|s| match s.as_str() {
                "store" => Ok(HandoverSinkKind::Store),
                "gitRef" | "git-ref" => Ok(HandoverSinkKind::GitRef),
                "file" => Ok(HandoverSinkKind::File),
                "command" => Ok(HandoverSinkKind::Command),
                _ => Err("invalid sink".to_owned()),
            })
            .collect::<Result<Vec<_>, _>>()?;
        let request_id = format!("handover-request-{}", noko_work::ids::new_local_suffix());
        transaction(ctx, root, |tx| {
            request::request(
                tx,
                request::RequestInput {
                    request_id: &request_id,
                    task_id: id,
                    reason: values.get("reason").map_or("manual", String::as_str),
                    immediate: flags.contains("now"),
                    target: values.get("to").map(String::as_str),
                    sinks: &sinks,
                    requested_at: chrono::Utc::now(),
                },
            )
            .map_err(|e| e.to_string())
        })
    })();
    result(output)
}
pub(super) fn answer(
    ctx: &Composition,
    root: &Path,
    id: &str,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
) -> ExitStatus {
    let output = (|| {
        if noko_work::workstore::open_read_only(root)
            .map_err(|e| e.to_string())?
            .is_none()
        {
            return Err("work store not found".to_owned());
        }
        let packet = handover::latest_handover(root, id)
            .map_err(|e| e.to_string())?
            .ok_or("handover not found")?;
        let packet_id = packet
            .packet
            .properties
            .get("id")
            .and_then(serde_json::Value::as_str)
            .ok_or("missing handover id")?;
        let question = values.get("question").ok_or("--question is required")?;
        let answer = if let Some(value) = values.get("answer-json") {
            serde_json::from_str(value).map_err(|e| format!("invalid answer JSON: {e}"))?
        } else if let Some(path) = values.get("answer-file") {
            serde_json::from_slice(&std::fs::read(path).map_err(|e| e.to_string())?)
                .map_err(|e| format!("invalid answer JSON: {e}"))?
        } else if let Some(value) = values.get("text").or_else(|| values.get("option")) {
            serde_json::Value::String(value.clone())
        } else if flags.contains("use-default") {
            let properties = &packet.packet.properties;
            let schema = properties
                .get("questions")
                .and_then(serde_json::Value::as_array)
                .and_then(|rows| {
                    rows.iter().find(|row| {
                        row.get("id").and_then(serde_json::Value::as_str) == Some(question)
                    })
                })
                .and_then(|row| row.get("answerSchema"))
                .or_else(|| {
                    properties
                        .get("reason")
                        .and_then(|r| r.get("question"))
                        .filter(|q| {
                            q.get("id").and_then(serde_json::Value::as_str) == Some(question)
                        })
                        .and_then(|q| q.get("answerSchema"))
                });
            schema
                .and_then(|schema| schema.get("default"))
                .cloned()
                .ok_or("question has no default answer")?
        } else {
            return Err("an answer is required".to_owned());
        };
        let unique = noko_work::ids::new_local_suffix();
        let decision = Decision {
            id: DecisionId::new(format!("decision-{unique}")).map_err(|e| e.to_string())?,
            task_id: TaskId::new(id).map_err(|e| e.to_string())?,
            attempt_id: None,
            producer: DecisionProducer::Human,
            kind: DecisionKind::Answer {
                handover_id: HandoverId::new(packet_id).map_err(|e| e.to_string())?,
                question_id: question.clone(),
                answer,
            },
            reason: values
                .get("principal")
                .cloned()
                .unwrap_or_else(|| "local".into()),
            caused_by: vec![],
            created_at: chrono::Utc::now(),
        };
        transaction(ctx, root, |tx| {
            handover::record_answer(
                tx,
                &decision,
                handover::AnswerIds {
                    evidence_id: &format!("evidence-{unique}"),
                    reservation_id: &format!("reservation-{unique}"),
                },
                &Default::default(),
            )
            .map_err(|e| e.to_string())
        })?;
        Ok(super::sorted(
            serde_json::json!({"taskId": id, "state": "scheduled"}),
        ))
    })();
    result(output)
}

pub(super) fn reconcile(ctx: &Composition, root: &Path, flags: &BTreeSet<String>) -> ExitStatus {
    let output = (|| {
        if !flags.contains("expired-leases") {
            return Err("--expired-leases is required".to_owned());
        }
        let Some(db) = noko_work::workstore::open_read_only(root).map_err(|e| e.to_string())?
        else {
            return Ok(Vec::<String>::new());
        };
        let conn = db.connection();
        let exists: bool = conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='work_leases')", [], |r| r.get::<_, i64>(0).map(|v| v != 0)).map_err(|e| e.to_string())?;
        if !exists {
            return Ok(Vec::new());
        }
        let mut stmt = conn.prepare("SELECT session_id FROM work_leases WHERE state='active' AND julianday(expires_at)<julianday(?1) ORDER BY session_id").map_err(|e| e.to_string())?;
        let now = chrono::Utc::now();
        let ids = stmt
            .query_map(params![now.to_rfc3339()], |r| r.get::<_, String>(0))
            .map_err(|e| e.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;
        drop(stmt);
        drop(db);
        if !flags.contains("dry-run") && !ids.is_empty() {
            transaction(ctx, root, |tx| {
                for id in &ids {
                    noko_work::workstore::orphan::fence_orphan(tx, id, now)
                        .map_err(|e| e.to_string())?;
                }
                Ok(())
            })?;
        }
        Ok(ids)
    })();
    result(output)
}

pub(super) fn decide(
    ctx: &Composition,
    root: &Path,
    id: &str,
    values: &BTreeMap<String, String>,
    flags: &BTreeSet<String>,
) -> ExitStatus {
    let output = (|| {
        let choices = ["accept", "reject", "rerun", "cancel"]
            .into_iter()
            .filter(|f| flags.contains(*f))
            .collect::<Vec<_>>();
        if choices.len() != 1 {
            return Err("select one decision".to_owned());
        }
        let expected = values
            .get("expected-version")
            .ok_or("--expected-version is required")?
            .parse::<u64>()
            .map_err(|_| "invalid expected version")?;
        transaction(ctx, root, |tx| {
            let conn = tx.connection();
            let (attempt, session): (String, String) = conn.query_row("SELECT attempt_id,session_id FROM work_attempts WHERE task_id=?1 ORDER BY generation DESC LIMIT 1", params![id], |r| Ok((r.get(0)?,r.get(1)?))).map_err(|e| e.to_string())?;
            if choices[0] == "cancel" {
                let version: i64 = conn
                    .query_row(
                        "SELECT version FROM work_tasks WHERE id=?1",
                        params![id],
                        |r| r.get(0),
                    )
                    .map_err(|e| e.to_string())?;
                if u64::try_from(version).ok() != Some(expected) {
                    return Err("task version conflict".into());
                }
                noko_work::workstore::cancel::request(
                    tx,
                    &session,
                    noko_work::workstore::cancel::CancellationKind::Cancel,
                )
                .map_err(|e| e.to_string())?;
            } else {
                let unique = noko_work::ids::new_local_suffix();
                let decision = Decision {
                    id: DecisionId::new(
                        values
                            .get("decision-id")
                            .cloned()
                            .unwrap_or_else(|| format!("decision-{unique}")),
                    )
                    .map_err(|e| e.to_string())?,
                    task_id: TaskId::new(id).map_err(|e| e.to_string())?,
                    attempt_id: Some(
                        noko_work::ids::AttemptId::new(attempt).map_err(|e| e.to_string())?,
                    ),
                    producer: DecisionProducer::Human,
                    kind: match choices[0] {
                        "rerun" => DecisionKind::Rerun { from_step_id: None },
                        "accept" => DecisionKind::Accept,
                        _ => DecisionKind::Reject {
                            reason: values.get("reason").cloned().unwrap_or_default(),
                        },
                    },
                    reason: values
                        .get("principal")
                        .cloned()
                        .unwrap_or_else(|| "local".into()),
                    caused_by: vec![],
                    created_at: chrono::Utc::now(),
                };
                if choices[0] == "rerun" {
                    noko_work::workstore::start::apply_human_full_rerun(tx, expected, &decision)
                } else {
                    noko_work::workstore::start::apply_human_terminal_decision(
                        tx, expected, &decision,
                    )
                }
                .map_err(|e| e.to_string())?;
            }
            Ok(super::sorted(
                serde_json::json!({"taskId":id,"decision":choices[0]}),
            ))
        })
    })();
    result(output)
}
