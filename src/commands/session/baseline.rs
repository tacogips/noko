use super::Command;
use crate::{cli::exit::ExitStatus, composition::session_store::LocalSessionStore};
use noko_loop::supporting::{RegressionVerdict, regression_verdict};
use noko_session::{SessionId, SessionStore};

fn sorted(mut value: serde_json::Value) -> serde_json::Value {
    value.sort_all_objects();
    value
}

fn baseline(store: &LocalSessionStore) -> Result<Option<(String, Option<String>)>, String> {
    let entries = store
        .store
        .transaction(|tx| noko_store_sqlite::loop_baseline::list(tx))
        .map_err(|e| e.to_string())?;
    match entries.as_slice() {
        [] => Ok(None),
        [(_, session, note)] => Ok(Some((session.clone(), note.clone()))),
        _ => Err("multiple workflow baselines exist; specify a baseline session".into()),
    }
}

pub(super) fn run(command: &Command, store: &LocalSessionStore) -> Result<ExitStatus, String> {
    let existing = if command.action == "baseline set" {
        None
    } else {
        baseline(store)?
    };
    match command.action.as_str() {
        "baseline" => {
            println!("Usage: noko loop baseline <set|show|clear>");
            Ok(ExitStatus::Success)
        }
        "baseline show" => {
            let (session, note) = existing.ok_or("no loop baseline set")?;
            println!(
                "{}",
                sorted(serde_json::json!({"session": session, "note": note}))
            );
            Ok(ExitStatus::Success)
        }
        "baseline clear" => {
            if let Some((session, _)) = existing {
                let id = SessionId::new(session).map_err(|e| e.to_string())?;
                let snapshot = store.store.load(&id).map_err(|e| e.to_string())?;
                store
                    .store
                    .transaction(|tx| {
                        noko_store_sqlite::loop_baseline::clear(tx, snapshot.workflow_id.as_str())
                    })
                    .map_err(|e| e.to_string())?;
            }
            Ok(ExitStatus::Success)
        }
        "baseline set" => {
            let id = SessionId::new(
                command
                    .value("session")
                    .ok_or("missing --session")?
                    .to_owned(),
            )
            .map_err(|e| e.to_string())?;
            let snapshot = store.store.load(&id).map_err(|e| e.to_string())?;
            if super::gates::decisions(store, &snapshot, None)?.is_empty() {
                return Err("session has no recorded gate decisions".into());
            }
            store
                .store
                .transaction(|tx| {
                    if noko_store_sqlite::loop_baseline::get(tx, snapshot.workflow_id.as_str())?
                        .is_some()
                        && !command.options.contains_key("force")
                    {
                        return Err(noko_session::StoreError::Backend(
                            "baseline already exists; use --force to replace it".into(),
                        ));
                    }
                    noko_store_sqlite::loop_baseline::set(
                        tx,
                        snapshot.workflow_id.as_str(),
                        id.as_str(),
                        command.value("note"),
                    )
                })
                .map_err(|e| e.to_string())?;
            Ok(ExitStatus::Success)
        }
        "findings" => {
            let id = SessionId::new(
                command
                    .positional
                    .first()
                    .ok_or("missing session id")?
                    .clone(),
            )
            .map_err(|e| e.to_string())?;
            let snapshot = store.store.load(&id).map_err(|e| e.to_string())?;
            let findings: Vec<_> = super::gates::decisions(store, &snapshot, None)?
                .into_iter()
                .flat_map(|gate| gate.blocking_findings)
                .collect();
            println!("{}", sorted(serde_json::json!({"findings": findings})));
            Ok(ExitStatus::Success)
        }
        "diff" => {
            let baseline_id = command
                .value("baseline")
                .or_else(|| existing.as_ref().map(|(id, _)| id.as_str()))
                .ok_or("missing baseline session")?;
            let candidate_id = command
                .positional
                .first()
                .ok_or("missing candidate session id")?;
            let before = store
                .store
                .load(&SessionId::new(baseline_id.to_owned()).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?;
            let after = store
                .store
                .load(&SessionId::new(candidate_id.clone()).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?;
            let before = serde_json::to_value(super::gates::decisions(store, &before, None)?)
                .map_err(|e| e.to_string())?;
            let after = serde_json::to_value(super::gates::decisions(store, &after, None)?)
                .map_err(|e| e.to_string())?;
            let changes: Vec<_> = noko_loop::supporting::structural_diff(&before, &after).into_iter().map(|change| serde_json::json!({"path":change.path,"before":change.before,"after":change.after})).collect();
            println!(
                "{}",
                serde_json::to_string(&sorted(serde_json::Value::Array(changes)))
                    .map_err(|e| e.to_string())?
            );
            Ok(ExitStatus::Success)
        }
        "regress" => {
            let Some((id, _)) = existing else {
                eprintln!("no loop baseline recorded");
                return Ok(ExitStatus::NoEvidence);
            };
            let id = SessionId::new(id).map_err(|e| e.to_string())?;
            let before = store.store.load(&id).map_err(|e| e.to_string())?;
            let before_gates = super::gates::decisions(store, &before, None)?;
            let mut sessions = super::inspect::snapshots(store)?;
            sessions.retain(|s| {
                s.workflow_id == before.workflow_id
                    && s.session_id != before.session_id
                    && s.created_at >= before.created_at
            });
            sessions.sort_by_key(|s| std::cmp::Reverse(s.created_at));
            for after in sessions {
                let after_gates = super::gates::decisions(store, &after, None)?;
                if after_gates.is_empty() {
                    continue;
                }
                let mut compared = 0;
                let mut regressed = false;
                for gate in &after_gates {
                    if let Some(previous) = before_gates
                        .iter()
                        .rev()
                        .find(|previous| previous.gate_id == gate.gate_id)
                    {
                        compared += 1;
                        regressed |=
                            regression_verdict(previous, gate) == RegressionVerdict::Regressed;
                    }
                }
                if compared == 0 {
                    return Err("no matching gates in baseline and candidate".into());
                }
                println!(
                    "{}",
                    sorted(
                        serde_json::json!({"baseline": before.session_id, "session": after.session_id, "compared": compared, "regressed": regressed})
                    )
                );
                return Ok(if regressed {
                    ExitStatus::LoopGate
                } else {
                    ExitStatus::Success
                });
            }
            eprintln!("no candidate loop evidence recorded");
            Ok(ExitStatus::NoEvidence)
        }
        _ => Err("unknown baseline action".into()),
    }
}
