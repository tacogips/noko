//! In-run vendor session reuse (`sessionPolicy`), following Riela.
//!
//! A turn that ends successfully remembers its vendor conversation under the
//! session and step that ran it. A step with `mode: reuse` continues the
//! conversation of the step it inherits from, or of its own previous turn. The
//! memory lives only as long as the run loop of the session: a resume after a
//! restart, and every fanout branch or callee (each has its own session),
//! starts a new conversation.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, PoisonError},
};

use noko_runner::dispatch::{AttemptEventSink, ObservedBackendEvent, VENDOR_SESSION_EVENT_KIND};
use noko_session::{AdapterError, AdapterFuture};
use serde_json::{Map, Value};

/// Vendor conversations of the runs in progress, by session and step.
#[derive(Default)]
pub struct VendorSessions(Mutex<BTreeMap<(String, String), String>>);

impl VendorSessions {
    fn entries(&self) -> std::sync::MutexGuard<'_, BTreeMap<(String, String), String>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The conversation last bound to `step` in `session`.
    #[must_use]
    pub fn get(&self, session: &str, step: &str) -> Option<String> {
        self.entries()
            .get(&(session.to_owned(), step.to_owned()))
            .cloned()
    }

    pub fn set(&self, session: &str, step: &str, vendor_session: String) {
        self.entries()
            .insert((session.to_owned(), step.to_owned()), vendor_session);
    }

    /// Forget every conversation of `session`.
    pub fn end_run(&self, session: &str) {
        self.entries().retain(|(owner, _), _| owner != session);
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries().is_empty()
    }
}

/// The authored `sessionPolicy` of one step.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct SessionPolicy {
    pub reuse: bool,
    /// The step whose conversation to continue; the step itself when absent.
    /// Kept as authored: Riela looks the id up without trimming it.
    pub inherit_from: Option<String>,
}

impl SessionPolicy {
    pub(super) fn parse(payload: &Map<String, Value>) -> Result<Self, AdapterError> {
        let invalid = || AdapterError("invalid agent sessionPolicy".into());
        let policy = match payload.get("sessionPolicy") {
            None | Some(Value::Null) => return Ok(Self::default()),
            Some(Value::Object(policy)) => policy,
            Some(_) => return Err(invalid()),
        };
        let reuse = match policy.get("mode") {
            None | Some(Value::Null) => false,
            Some(Value::String(mode)) if mode == "new" => false,
            Some(Value::String(mode)) if mode == "reuse" => true,
            Some(_) => return Err(invalid()),
        };
        let inherit_from = match policy.get("inheritFromStepId") {
            None | Some(Value::Null) => None,
            Some(Value::String(step)) => Some(step.clone()),
            Some(_) => return Err(invalid()),
        };
        Ok(Self {
            reuse,
            inherit_from: inherit_from.filter(|_| reuse),
        })
    }

    /// The step whose conversation a dispatch of `step` continues, if it reuses.
    pub(super) fn source<'a>(&'a self, step: &'a str) -> Option<&'a str> {
        self.reuse
            .then(|| self.inherit_from.as_deref().unwrap_or(step))
    }
}

/// Remembers the conversation of a turn before the receipt is persisted.
pub(super) struct RecordingSink {
    pub inner: Arc<dyn AttemptEventSink>,
    pub sessions: Arc<VendorSessions>,
    pub session: String,
    pub step: String,
}

impl AttemptEventSink for RecordingSink {
    fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        if event.kind == VENDOR_SESSION_EVENT_KIND
            && let Some(id) = &event.backend_session_id
        {
            self.sessions
                .set(&self.session, &self.step, id.as_str().to_owned());
        }
        self.inner.on_event(event)
    }

    fn request<'a>(
        &'a self,
        id: String,
        interaction: noko_runner::library_events::Interaction,
    ) -> AdapterFuture<'a, Value> {
        self.inner.request(id, interaction)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn policy(value: Value) -> Result<SessionPolicy, AdapterError> {
        SessionPolicy::parse(&json!({"sessionPolicy": value}).as_object().unwrap().clone())
    }

    #[test]
    fn a_step_continues_its_own_or_an_inherited_conversation() {
        assert_eq!(policy(json!({})).unwrap().source("a"), None);
        assert_eq!(policy(json!({"mode":"new"})).unwrap().source("a"), None);
        assert_eq!(
            policy(json!({"mode":"reuse"})).unwrap().source("a"),
            Some("a")
        );
        assert_eq!(
            policy(json!({"mode":"reuse","inheritFromStepId":"b"}))
                .unwrap()
                .source("a"),
            Some("b")
        );
        // Inheritance without reuse is a validation error; a dispatch ignores it.
        assert_eq!(
            policy(json!({"mode":"new","inheritFromStepId":"b"}))
                .unwrap()
                .source("a"),
            None
        );
        for invalid in [json!("reuse"), json!({"mode":"other"}), json!({"mode":1})] {
            assert!(policy(invalid).is_err());
        }
        assert_eq!(SessionPolicy::parse(&Map::new()).unwrap().source("a"), None);
    }

    #[test]
    fn conversations_end_with_the_run_of_their_session() {
        let sessions = VendorSessions::default();
        sessions.set("s1", "a", "v1".into());
        sessions.set("s2", "a", "v2".into());
        assert_eq!(sessions.get("s1", "a").as_deref(), Some("v1"));
        sessions.set("s1", "a", "v3".into());
        assert_eq!(sessions.get("s1", "a").as_deref(), Some("v3"));
        sessions.end_run("s1");
        assert_eq!(sessions.get("s1", "a"), None);
        assert_eq!(sessions.get("s2", "a").as_deref(), Some("v2"));
        sessions.end_run("s2");
        assert!(sessions.is_empty());
    }
}
