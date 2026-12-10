//! Comparisons against the product mutation transition.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_meta_journal::{JournalEvent, MutationState, ReconcileVerdict, transition};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Social.MetaJournal",
        function: "casHead",
        kind: AdapterKind::Relational {
            call: cas_head,
            relation: journal_projection,
            why: "journal-projection: actual trustedhead framed CAS",
        },
    },
    AdapterEntry {
        module: "Plugins.Social.MetaJournal",
        function: "recoverPending",
        kind: AdapterKind::Relational {
            call: recover_pending,
            relation: journal_projection,
            why: "journal-projection: persisted intent and broker recovery",
        },
    },
    AdapterEntry {
        module: "Plugins.Social.MetaJournal",
        function: "rotationCheckpoint",
        kind: AdapterKind::Relational {
            call: rotation_checkpoint,
            relation: journal_projection,
            why: "journal-projection: observe on-disk namespace and retirement state at the checkpoint",
        },
    },
    AdapterEntry {
        module: "Plugins.Social.MetaJournal",
        function: "transition",
        kind: AdapterKind::Direct { call: apply },
    },
    AdapterEntry {
        module: "Plugins.Social.MetaJournal",
        function: "durableReplay",
        kind: AdapterKind::Relational {
            call: durable_replay,
            relation: journal_projection,
            why: "journal-projection: reopen the persisted journal after every event",
        },
    },
];

fn variant(value: &Value, fields: &[&str]) -> Result<String, AdapterError> {
    crate::canon::exact_keys(value, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&value["fields"], fields)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    value["kind"]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| AdapterError::Decode("kind".into()))
}
fn apply(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["state", "event"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let state = match variant(&input["state"], &[])?.as_str() {
        "prepared" => MutationState::Prepared,
        "inFlight" => MutationState::InFlight,
        "succeeded" => MutationState::Succeeded,
        "outcomeUnknown" => MutationState::OutcomeUnknown,
        "failedSafeToRetry" => MutationState::FailedSafeToRetry,
        _ => return Err(AdapterError::Decode("state".into())),
    };
    Ok(encode_state(transition(
        state,
        decode_event(&input["event"])?,
    )))
}
fn decode_event(ev: &Value) -> Result<JournalEvent, AdapterError> {
    let fields: &[&str] = if ev["kind"] == "reconcile" {
        &["v"]
    } else {
        &[]
    };
    let event = match variant(ev, fields)?.as_str() {
        "beginSend" => JournalEvent::BeginSend,
        "http2xx" => JournalEvent::HttpSuccess,
        "http4xxSafe" => JournalEvent::HttpSafeFailure,
        "ambiguousOr3xx" => JournalEvent::Ambiguous,
        "reconcile" => JournalEvent::Reconcile(match variant(&ev["fields"]["v"], &[])?.as_str() {
            "verifiedEffect" => ReconcileVerdict::VerifiedEffect,
            "verifiedNoEffect" => ReconcileVerdict::VerifiedNoEffect,
            "pending" => ReconcileVerdict::Pending,
            "unavailable" => ReconcileVerdict::Unavailable,
            _ => return Err(AdapterError::Decode("verdict".into())),
        }),
        _ => return Err(AdapterError::Decode("event".into())),
    };
    Ok(event)
}
fn encode_state(state: MutationState) -> Value {
    let kind = match state {
        MutationState::Prepared => "prepared",
        MutationState::InFlight => "inFlight",
        MutationState::Succeeded => "succeeded",
        MutationState::OutcomeUnknown => "outcomeUnknown",
        MutationState::FailedSafeToRetry => "failedSafeToRetry",
    };
    json!({"kind": kind, "fields": {}})
}

fn durable_replay(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["events"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let events = input["events"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("events".into()))?;
    let events = events
        .iter()
        .map(decode_event)
        .collect::<Result<Vec<_>, _>>()?;
    let directory = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = directory.path().join("journal");
    let journal = noko_plugin_meta_journal::DurableJournal::open(&path)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    journal
        .prepare("mutation")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if !matches!(
        journal.prepare("mutation"),
        Err(noko_plugin_meta_journal::JournalError::AlreadyExists)
    ) {
        return Err(AdapterError::Rust(
            "duplicate prepare was not rejected".into(),
        ));
    }
    drop(journal);
    for event in events {
        let journal = noko_plugin_meta_journal::DurableJournal::open(&path)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        match journal.advance("mutation", event) {
            Ok(_) | Err(noko_plugin_meta_journal::JournalError::InvalidTransition) => {}
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        }
    }
    let journal = noko_plugin_meta_journal::DurableJournal::open(&path)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(encode_state(
        journal
            .state("mutation")
            .map_err(|e| AdapterError::Rust(e.to_string()))?,
    ))
}
fn journal_projection(_: &Value, expected: &Value, actual: &Value) -> bool {
    expected == actual
}

fn rotation_checkpoint(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_meta_journal::{DurableJournal, JournalError};
    crate::canon::exact_keys(input, &["phase"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let phase = input["phase"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("phase".into()))?;
    if !["before", "retired", "complete"].contains(&phase) {
        return Err(AdapterError::Decode("unknown rotation phase".into()));
    }
    let directory = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = directory.path().join("journal");
    let journal = DurableJournal::open(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    const OLD: &str = "c1b6d40d-b8f7-44c3-8c65-4df8cf5e7c33";
    std::fs::write(path.join(".namespace"), OLD).map_err(|e| AdapterError::Rust(e.to_string()))?;
    if phase == "retired" {
        if !matches!(
            journal.rotate_with_checkpoint(|| Err(JournalError::NamespaceDenied)),
            Err(JournalError::NamespaceDenied)
        ) {
            return Err(AdapterError::Rust(
                "rotation did not stop at retirement".into(),
            ));
        }
    } else if phase == "complete" {
        journal
            .rotate_namespace()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let project = || -> Result<&str, AdapterError> {
        let current = std::fs::read_to_string(path.join(".namespace"))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let retired_path = path.join(".retired");
        let retired: Vec<String> = match std::fs::read(retired_path) {
            Ok(bytes) => {
                serde_json::from_slice(&bytes).map_err(|e| AdapterError::Rust(e.to_string()))?
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(e) => return Err(AdapterError::Rust(e.to_string())),
        };
        Ok(if retired.contains(&current) {
            "denied"
        } else if current == OLD {
            "old"
        } else {
            "new"
        })
    };
    let before = project()?;
    let recovered = match journal.recover_rotation() {
        Ok(_) => "recovered",
        Err(JournalError::NamespaceDenied) => "denied",
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
    };
    Ok(json!([before, project()?, recovered]))
}

fn scenario(input: &Value) -> Result<&str, AdapterError> {
    crate::canon::exact_keys(input, &["case"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    input["case"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("case".into()))
}
fn runtime() -> Result<tokio::runtime::Runtime, AdapterError> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))
}
fn cas_head(input: &Value) -> Result<Value, AdapterError> {
    let (head, expected, next) = match scenario(input)? {
        "empty" => (None, None, ""),
        "fresh" => (None, None, "new"),
        "match" => (Some("old"), Some("old"), "new"),
        "stale" => (Some("old"), None, "new"),
        _ => return Err(AdapterError::Decode("unknown cas case".into())),
    };
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = runtime()?
        .block_on(
            noko_plugin_meta_trustedhead::formal_hooks::compare_and_set_head(
                dir.path(),
                head,
                expected.map(str::to_owned),
                next.to_owned(),
            ),
        )
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(result))
}
fn recover_pending(input: &Value) -> Result<Value, AdapterError> {
    let phase = scenario(input)?;
    if !["old", "new", "forged"].contains(&phase) {
        return Err(AdapterError::Decode("unknown recovery case".into()));
    }
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = runtime()?
        .block_on(noko_plugin_meta_journal::formal_hooks::recover_pending(
            &dir.path().join("journal"),
            phase,
        ))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(result))
}
