//! Riela-shaped reply for resume or continue of a finished session. No
//! definition is loaded and nothing is executed or written.
use crate::cli::exit::ExitStatus;
use noko_graphql::execution::{resume_refusal, terminal_status};
use noko_session::SessionSnapshot;
use serde_json::{Value, json};

/// `Some` for every session state the execution provider also answers.
pub(super) fn answer(snapshot: &SessionSnapshot) -> Option<Value> {
    let status = terminal_status(snapshot.status)?;
    let id = snapshot.session_id.as_str();
    // A cancelled session is refused, as Riela refuses it.
    if let Some(error) = resume_refusal(snapshot) {
        return Some(json!({
            "error": error,
            "exitCode": 1,
            "sessionId": id,
            "status": status,
            "type": "resume_result",
        }));
    }
    Some(json!({
        "exitCode": 0,
        "recovery": {
            "attemptNumber": 1,
            "childSessionIds": [],
            "entryMode": "resume",
            "inputReusePolicy": "existing-session",
            "parentSessionId": id,
            "preservedFailureEvidenceRefs": [],
            "reason": "resume existing session",
            "rootSessionId": snapshot.root_session_id.as_str(),
            "sourceSessionId": id,
        },
        "sessionId": id,
        "sourceSessionId": id,
        "status": status,
        "type": "resume_result",
    }))
}

/// Print the reply in the requested output mode and return its exit status.
pub(super) fn print(reply: &Value, json_output: bool) -> ExitStatus {
    let error = reply["error"].as_str();
    if json_output {
        println!("{reply}");
    } else if let Some(error) = error {
        eprintln!("{error}");
    } else {
        println!(
            "session {} is already {}",
            reply["sessionId"].as_str().unwrap_or_default(),
            reply["status"].as_str().unwrap_or_default()
        );
    }
    if error.is_some() {
        ExitStatus::Failure
    } else {
        ExitStatus::Success
    }
}
