//! Serve-owned registry of confined ACP transports for canonical handoffs.
use std::{
    collections::HashMap,
    sync::{Arc, Mutex as StdMutex},
};

use noko_app_core::canonical_thread::CanonicalThread;
#[cfg(test)]
use noko_tui::delegator::acp::AcpTransport;
use noko_tui::delegator::{Delegator, HandoffError, HarnessId, HarnessTransport, SandboxCaps};
use noko_tui::views::drone_inspector::RedactedText;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

struct Session {
    harness: HarnessId,
    requested: SandboxCaps,
    host: SandboxCaps,
    topic: SandboxCaps,
    thread_id: Option<noko_orchestrator::ids::ThreadRef>,
    delegator: Option<Delegator>,
    transport: Transport,
}

enum Transport {
    #[cfg(test)]
    Acp(AcpTransport),
    Queue(
        noko_ai_agents::driver::acp_external::handoff::HandoffQueue,
        SandboxCaps,
    ),
    #[cfg(test)]
    Capture(Arc<std::sync::Mutex<Vec<String>>>),
}

#[derive(Debug)]
enum TransportError {
    Busy,
    Failed,
}

fn queue_error(
    error: noko_ai_agents::driver::acp_external::handoff::HandoffError,
) -> TransportError {
    match error {
        noko_ai_agents::driver::acp_external::handoff::HandoffError::Busy => TransportError::Busy,
        noko_ai_agents::driver::acp_external::handoff::HandoffError::Closed
        | noko_ai_agents::driver::acp_external::handoff::HandoffError::TooLarge => {
            TransportError::Failed
        }
    }
}

impl HarnessTransport for Transport {
    type Error = TransportError;
    async fn reuse(
        &mut self,
        harness: HarnessId,
        session: u64,
        caps: SandboxCaps,
    ) -> Result<(), Self::Error> {
        let _ = (harness, session, caps);
        match self {
            #[cfg(test)]
            Self::Acp(t) => t
                .reuse(harness, session, caps)
                .await
                .map_err(|_| TransportError::Failed),
            Self::Queue(_, _) => Err(TransportError::Busy),
            #[cfg(test)]
            Self::Capture(_) => Ok(()),
        }
    }
    async fn resume(
        &mut self,
        harness: HarnessId,
        session: u64,
        delta: &[(u64, RedactedText)],
        caps: SandboxCaps,
    ) -> Result<(), Self::Error> {
        let _ = (harness, session);
        match self {
            #[cfg(test)]
            Self::Acp(t) => t
                .resume(harness, session, delta, caps)
                .await
                .map_err(|_| TransportError::Failed),
            Self::Queue(queue, enforced) if enforced.intersect(caps) == *enforced => queue
                .deliver(
                    delta
                        .iter()
                        .map(|(_, text)| text.as_str())
                        .collect::<Vec<_>>()
                        .join("\n"),
                )
                .await
                .map_err(queue_error),
            Self::Queue(_, _) => Err(TransportError::Failed),
            #[cfg(test)]
            Self::Capture(c) => {
                c.lock()
                    .unwrap()
                    .extend(delta.iter().map(|(_, text)| text.as_str().to_owned()));
                Ok(())
            }
        }
    }
    async fn fresh(
        &mut self,
        harness: HarnessId,
        session: u64,
        summary: &RedactedText,
        caps: SandboxCaps,
    ) -> Result<(), Self::Error> {
        let _ = (harness, session);
        match self {
            #[cfg(test)]
            Self::Acp(t) => t
                .fresh(harness, session, summary, caps)
                .await
                .map_err(|_| TransportError::Failed),
            Self::Queue(queue, enforced) if enforced.intersect(caps) == *enforced => queue
                .deliver(summary.as_str().to_owned())
                .await
                .map_err(queue_error),
            Self::Queue(_, _) => Err(TransportError::Failed),
            #[cfg(test)]
            Self::Capture(c) => {
                c.lock().unwrap().push(summary.as_str().to_owned());
                Ok(())
            }
        }
    }
}
struct Entry {
    cancelled: CancellationToken,
    session: Mutex<Session>,
}

/// Owns transports for the lifetime of the serve instance.
#[derive(Default)]
pub(crate) struct AcpRegistry {
    sessions: StdMutex<HashMap<String, Arc<Entry>>>,
}

impl AcpRegistry {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Register a transport and its separately validated host and target policies.
    #[cfg(test)]
    pub(crate) async fn register(
        &self,
        session_id: String,
        harness: HarnessId,
        host: SandboxCaps,
        topic: SandboxCaps,
        requested: SandboxCaps,
        transport: AcpTransport,
    ) -> Result<(), &'static str> {
        self.register_transport(
            session_id,
            harness,
            host,
            topic,
            requested,
            Transport::Acp(transport),
        )
        .await
    }

    async fn register_transport(
        &self,
        session_id: String,
        harness: HarnessId,
        host: SandboxCaps,
        topic: SandboxCaps,
        requested: SandboxCaps,
        transport: Transport,
    ) -> Result<(), &'static str> {
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|_| "HANDOFF_REGISTRY_UNAVAILABLE")?;
        if sessions.contains_key(&session_id) {
            return Err("HANDOFF_DUPLICATE_SESSION");
        }
        sessions.insert(
            session_id,
            Arc::new(Entry {
                cancelled: CancellationToken::new(),
                session: Mutex::new(Session {
                    harness,
                    requested,
                    host,
                    topic,
                    thread_id: None,
                    delegator: Some(Delegator::new(harness, 1, host, topic)),
                    transport,
                }),
            }),
        );
        Ok(())
    }

    #[cfg(test)]
    pub(crate) async fn deregister(&self, session_id: &str) {
        if let Some(entry) = self
            .sessions
            .lock()
            .ok()
            .and_then(|mut sessions| sessions.remove(session_id))
        {
            entry.cancelled.cancel();
        }
    }

    pub(crate) async fn contains(&self, session_id: &str) -> bool {
        self.sessions
            .lock()
            .ok()
            .is_some_and(|sessions| sessions.contains_key(session_id))
    }

    #[cfg(test)]
    pub(super) fn handoff_waiting(&self, session_id: &str) -> bool {
        self.sessions
            .lock()
            .ok()
            .and_then(|map| map.get(session_id).cloned())
            .is_some_and(|entry| entry.session.try_lock().is_err())
    }

    #[cfg(test)]
    pub(super) async fn register_capture(
        &self,
        session_id: &str,
        received: Arc<std::sync::Mutex<Vec<String>>>,
    ) {
        let caps = SandboxCaps::default();
        self.register_transport(
            session_id.to_owned(),
            HarnessId::Codex,
            caps,
            caps,
            caps,
            Transport::Capture(received),
        )
        .await
        .unwrap();
    }

    /// Build the handoff exclusively from the host's canonical thread.
    pub(crate) async fn handoff(
        &self,
        session_id: &str,
        thread: &CanonicalThread,
        redactor: &noko_redact::Redactor,
    ) -> Result<(), &'static str> {
        let entry = self
            .sessions
            .lock()
            .map_err(|_| "HANDOFF_REGISTRY_UNAVAILABLE")?
            .get(session_id)
            .cloned()
            .ok_or("HANDOFF_NO_SESSION")?;
        let mut session = tokio::select! {
            () = entry.cancelled.cancelled() => return Err("HANDOFF_NO_SESSION"),
            session = entry.session.lock() => session,
        };
        if entry.cancelled.is_cancelled() {
            return Err("HANDOFF_NO_SESSION");
        }
        if session.thread_id.is_some_and(|id| id != thread.id()) {
            return Err("HANDOFF_INVALID_THREAD");
        }
        let mut delegator = session.delegator.take().ok_or("HANDOFF_INVALID_THREAD")?;
        let result = if delegator.sync_host_thread(thread, redactor).is_err() {
            Err("HANDOFF_INVALID_THREAD")
        } else {
            let harness = session.harness;
            let requested = session.requested;
            tokio::select! {
                biased;
                result = delegator.switch(harness, requested, redactor, &mut session.transport) => {
                    result.map(|_| ()).map_err(|error| match error {
                        HandoffError::Transport(TransportError::Busy) => "HANDOFF_BUSY",
                        _ => "HANDOFF_TRANSPORT_FAILED",
                    })
                }
                () = entry.cancelled.cancelled() => Err("HANDOFF_NO_SESSION"),
            }
        };
        if result.is_ok() {
            session.thread_id = Some(thread.id());
        } else if session.thread_id.is_none() {
            // A failed first delivery must not retain the attempted transcript.
            delegator = Delegator::new(session.harness, 1, session.host, session.topic);
        }
        session.delegator = Some(delegator);
        result
    }
}

/// Trusted policy and registry for a confined ACP executor.
pub(crate) struct ExecutorRegistrar {
    pub registry: Arc<AcpRegistry>,
    pub host: SandboxCaps,
    pub topic: SandboxCaps,
    pub requested: SandboxCaps,
}

struct ExecutorRegistration {
    registry: Arc<AcpRegistry>,
    session_id: String,
}

impl Drop for ExecutorRegistration {
    fn drop(&mut self) {
        if let Ok(mut sessions) = self.registry.sessions.lock()
            && let Some(entry) = sessions.remove(&self.session_id)
        {
            entry.cancelled.cancel();
        }
    }
}

impl noko_ai_agents::driver::acp_external::handoff::HandoffRegistrar for ExecutorRegistrar {
    fn register<'a>(
        &'a self,
        session_id: &'a str,
        backend: noko_ai_agents::driver::acp_external::AcpBackend,
        queue: noko_ai_agents::driver::acp_external::handoff::HandoffQueue,
    ) -> noko_ai_agents::executor::BoxFuture<
        'a,
        Result<Box<dyn Send + Sync>, noko_ai_agents::core::AgentError>,
    > {
        Box::pin(async move {
            use noko_ai_agents::driver::acp_external::AcpBackend;
            let harness = match backend {
                AcpBackend::Cursor => HarnessId::Cursor,
                AcpBackend::OpenCode => HarnessId::OpenCode,
                AcpBackend::Kiro => HarnessId::Kiro,
                AcpBackend::Muse => HarnessId::Muse,
            };
            self.registry
                .register_transport(
                    session_id.to_owned(),
                    harness,
                    self.host,
                    self.topic,
                    self.requested,
                    Transport::Queue(queue, self.requested),
                )
                .await
                .map_err(|_| {
                    noko_ai_agents::core::AgentError::Process(
                        "ACP handoff registration failed".into(),
                    )
                })?;
            Ok(Box::new(ExecutorRegistration {
                registry: self.registry.clone(),
                session_id: session_id.to_owned(),
            }) as Box<dyn Send + Sync>)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn executor_registrar_registers_kiro_and_removes_it_on_drop() {
        use noko_ai_agents::driver::acp_external::{
            AcpBackend,
            handoff::{HandoffQueue, HandoffRegistrar},
        };

        let registry = Arc::new(AcpRegistry::new());
        let caps = SandboxCaps::default();
        let registrar = ExecutorRegistrar {
            registry: registry.clone(),
            host: caps,
            topic: caps,
            requested: caps,
        };
        let guard = registrar
            .register("kiro-session", AcpBackend::Kiro, HandoffQueue::default())
            .await
            .unwrap();
        let entry = registry
            .sessions
            .lock()
            .unwrap()
            .get("kiro-session")
            .cloned()
            .unwrap();
        assert_eq!(entry.session.lock().await.harness, HarnessId::Kiro);
        drop(guard);
        assert!(!registry.contains("kiro-session").await);
    }

    #[tokio::test]
    async fn executor_registrar_registers_muse_and_removes_it_on_drop() {
        use noko_ai_agents::driver::acp_external::{
            AcpBackend,
            handoff::{HandoffQueue, HandoffRegistrar},
        };

        let registry = Arc::new(AcpRegistry::new());
        let caps = SandboxCaps::default();
        let registrar = ExecutorRegistrar {
            registry: registry.clone(),
            host: caps,
            topic: caps,
            requested: caps,
        };
        let guard = registrar
            .register("muse-session", AcpBackend::Muse, HandoffQueue::default())
            .await
            .unwrap();
        let entry = registry
            .sessions
            .lock()
            .unwrap()
            .get("muse-session")
            .cloned()
            .unwrap();
        assert_eq!(entry.session.lock().await.harness, HarnessId::Muse);
        drop(guard);
        assert!(!registry.contains("muse-session").await);
    }

    #[tokio::test]
    async fn dispatcher_delivers_redacted_canonical_thread() {
        let dir = tempfile::tempdir().unwrap();
        let clock = Arc::new(noko_clock::SystemClock);
        let db = noko_orchestrator::db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("private/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap();
        let store = noko_orchestrator::research::ResearchThreadStore::new(
            db,
            clock,
            noko_redact::Redactor::new(),
        )
        .unwrap();
        let id = store.create(&"topic:example".parse().unwrap()).unwrap();
        store
            .append(
                id,
                noko_orchestrator::research::TurnRole::User,
                "hello synthetic-secret",
                &[],
                None,
            )
            .unwrap();
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_secret("synthetic-secret");
        let received = Arc::new(std::sync::Mutex::new(Vec::new()));
        let registry = AcpRegistry::new();
        let caps = SandboxCaps::default();
        registry
            .register_transport(
                "session".into(),
                HarnessId::Codex,
                caps,
                caps,
                caps,
                Transport::Capture(received.clone()),
            )
            .await
            .unwrap();
        let reader =
            |_: &str| CanonicalThread::read(&store, id).map_err(|_| "HANDOFF_INVALID_THREAD");
        let context = super::super::HandoffContext {
            registry: &registry,
            read_thread: &reader,
            redactor: &redactor,
            env: &Default::default(),
        };
        let result = super::super::tui_dispatch_with_handoff(
            "tui.handoff",
            &serde_json::json!({"target":"session", "thread_ref":"thread"}),
            dir.path(),
            dir.path(),
            Some(&context),
        )
        .await
        .unwrap();
        assert_eq!(result["ok"], true);
        let contents = received.lock().unwrap();
        assert_eq!(contents.len(), 1);
        assert!(contents[0].contains("hello"));
        assert!(!contents[0].contains("synthetic-secret"));
    }
    #[tokio::test]
    async fn production_handoff_service_delivers_and_binds_after_success() {
        let dir = tempfile::tempdir().unwrap();
        let clock = Arc::new(noko_clock::SystemClock);
        let db = noko_orchestrator::db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("bot/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap();
        let store = noko_orchestrator::research::ResearchThreadStore::new(
            db,
            clock,
            noko_redact::Redactor::new(),
        )
        .unwrap();
        let topic = "topic:example".parse().unwrap();
        let first = store.create(&topic).unwrap();
        let second = store.create(&topic).unwrap();
        store
            .append(
                first,
                noko_orchestrator::research::TurnRole::User,
                "hello synthetic-secret",
                &[],
                None,
            )
            .unwrap();
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_secret("synthetic-secret");
        let service =
            super::super::HandoffService::new(dir.path().canonicalize().unwrap(), redactor);
        let received = Arc::new(std::sync::Mutex::new(Vec::new()));
        let caps = SandboxCaps::default();
        service
            .registry
            .register_transport(
                "session".into(),
                HarnessId::Codex,
                caps,
                caps,
                caps,
                Transport::Capture(received.clone()),
            )
            .await
            .unwrap();
        let args = serde_json::json!({"target": "session", "thread_ref": first.to_string()});
        let response = service
            .dispatch(
                "tui.handoff",
                &args,
                &dir.path().canonicalize().unwrap(),
                &dir.path().canonicalize().unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response["ok"], true);
        {
            let contents = received.lock().unwrap();
            assert_eq!(contents.len(), 1);
            assert!(contents[0].contains("hello"));
            assert!(!contents[0].contains("synthetic-secret"));
        }
        let args = serde_json::json!({"target": "session", "thread_ref": second.to_string()});
        let response = service
            .dispatch(
                "tui.handoff",
                &args,
                &dir.path().canonicalize().unwrap(),
                &dir.path().canonicalize().unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response["error"], "HANDOFF_INVALID_THREAD");
    }
    fn transport() -> AcpTransport {
        AcpTransport::new(std::path::PathBuf::from("/"), CancellationToken::new())
    }
    #[tokio::test]
    async fn registration_rejects_duplicates_and_deregistration_allows_reuse() {
        let registry = AcpRegistry::new();
        let caps = SandboxCaps::default();
        registry
            .register(
                "session".into(),
                HarnessId::Codex,
                caps,
                caps,
                caps,
                transport(),
            )
            .await
            .unwrap();
        assert_eq!(
            registry
                .register(
                    "session".into(),
                    HarnessId::Codex,
                    caps,
                    caps,
                    caps,
                    transport()
                )
                .await,
            Err("HANDOFF_DUPLICATE_SESSION")
        );
        registry.deregister("session").await;
        registry
            .register(
                "session".into(),
                HarnessId::Codex,
                caps,
                caps,
                caps,
                transport(),
            )
            .await
            .unwrap();
    }
    #[tokio::test]
    async fn deregistration_cancels_a_waiting_handoff() {
        let root = std::env::temp_dir().canonicalize().unwrap();
        let dir = tempfile::Builder::new()
            .prefix("nk-")
            .tempdir_in(root)
            .unwrap();
        let clock = Arc::new(noko_clock::SystemClock);
        let db = noko_orchestrator::db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("private/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap();
        let redactor = noko_redact::Redactor::new();
        let store =
            noko_orchestrator::research::ResearchThreadStore::new(db, clock, redactor.clone())
                .unwrap();
        let id = store.create(&"topic:example".parse().unwrap()).unwrap();
        let thread = CanonicalThread::read(&store, id).unwrap();
        let registry = Arc::new(AcpRegistry::new());
        let caps = SandboxCaps::default();
        registry
            .register(
                "session".into(),
                HarnessId::Codex,
                caps,
                caps,
                caps,
                transport(),
            )
            .await
            .unwrap();
        let entry = registry
            .sessions
            .lock()
            .unwrap()
            .get("session")
            .unwrap()
            .clone();
        let held = entry.session.lock().await;
        let worker = {
            let registry = registry.clone();
            tokio::spawn(async move { registry.handoff("session", &thread, &redactor).await })
        };
        tokio::task::yield_now().await;
        registry.deregister("session").await;
        drop(held);
        assert_eq!(worker.await.unwrap(), Err("HANDOFF_NO_SESSION"));
    }
    #[tokio::test]
    async fn session_rejects_a_different_canonical_thread() {
        let root = std::env::temp_dir().canonicalize().unwrap();
        let dir = tempfile::Builder::new()
            .prefix("nk-")
            .tempdir_in(root)
            .unwrap();
        let clock = Arc::new(noko_clock::SystemClock);
        let db = noko_orchestrator::db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("private/orchestrator.sqlite"),
            clock.as_ref(),
        )
        .unwrap();
        let redactor = noko_redact::Redactor::new();
        let store =
            noko_orchestrator::research::ResearchThreadStore::new(db, clock, redactor.clone())
                .unwrap();
        let topic = "topic:example".parse().unwrap();
        let first = store.create(&topic).unwrap();
        let second = store.create(&topic).unwrap();
        store
            .append(
                first,
                noko_orchestrator::research::TurnRole::User,
                "first transcript",
                &[],
                None,
            )
            .unwrap();
        store
            .append(
                second,
                noko_orchestrator::research::TurnRole::User,
                "different transcript",
                &[],
                None,
            )
            .unwrap();
        let first = CanonicalThread::read(&store, first).unwrap();
        let second = CanonicalThread::read(&store, second).unwrap();
        let registry = AcpRegistry::new();
        let caps = SandboxCaps::default();
        registry
            .register(
                "session".into(),
                HarnessId::Codex,
                caps,
                caps,
                caps,
                transport(),
            )
            .await
            .unwrap();
        assert_eq!(
            registry.handoff("session", &first, &redactor).await,
            Err("HANDOFF_TRANSPORT_FAILED")
        );
        assert_eq!(
            registry.handoff("session", &second, &redactor).await,
            Err("HANDOFF_TRANSPORT_FAILED")
        );
    }
}
