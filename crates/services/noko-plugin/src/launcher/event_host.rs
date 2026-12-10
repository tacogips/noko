//! Owned bridge from async hosts to isolated streaming runtimes.
use super::{
    EventGrantRequest, EventStreamOptions, PluginLaunchError, PluginLaunchHost, PluginLauncher,
    StreamExit,
};
use crate::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::PluginId,
    registry::PluginStore,
};
use std::{
    sync::{Arc, OnceLock},
    time::{Duration, Instant},
};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

/// Owned inputs to one source stream.
pub struct EventStreamRequest {
    pub plugin: PluginId,
    pub hook: String,
    pub payload: serde_json::Value,
    pub arguments: Vec<String>,
    pub grant: EventGrantRequest,
    pub max_run: Duration,
    pub max_line_bytes: usize,
}
/// Owned launcher for streaming event hooks.
pub struct EventPluginHost {
    registry: PluginInvocationRegistry,
    stores: Vec<PluginStore>,
    admission: PluginAdmission,
    host: PluginLaunchHost,
    authorizer: Arc<EventLaunchAuthorizer>,
}

/// Authorizes an event executable under its declared host scopes.
pub type EventLaunchAuthorizer = dyn Fn(&PluginId, &std::path::Path, &[String]) -> Result<Box<dyn Send>, PluginLaunchError>
    + Send
    + Sync;
impl EventPluginHost {
    pub fn new(
        registry: PluginInvocationRegistry,
        stores: Vec<PluginStore>,
        admission: PluginAdmission,
        host: PluginLaunchHost,
        authorizer: Arc<EventLaunchAuthorizer>,
    ) -> Self {
        Self {
            registry,
            stores,
            admission,
            host,
            authorizer,
        }
    }
    pub fn registry(&self) -> &PluginInvocationRegistry {
        &self.registry
    }
    pub async fn run_event_stream(
        self: Arc<Self>,
        request: EventStreamRequest,
        records: mpsc::Sender<Vec<u8>>,
        cancel: CancellationToken,
    ) -> Result<StreamExit, PluginLaunchError> {
        tokio::task::spawn_blocking(move || {
            if cancel.is_cancelled() {
                return Err(PluginLaunchError::Cancelled);
            }
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| PluginLaunchError::ProcessFailed)?;
            let stores: Vec<_> = self.stores.iter().collect();
            let mut found = None;
            for store in &self.stores {
                let snapshot = store
                    .read()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?;
                if snapshot
                    .get(&request.plugin)
                    .is_some_and(|record| record.enabled())
                {
                    if found.is_some() {
                        return Err(PluginLaunchError::EntryUnavailable);
                    }
                    found = Some(store);
                }
            }
            let store = found.ok_or(PluginLaunchError::EntryUnavailable)?;
            let admitted = PluginLifecycle::new(store, &self.admission)
                .admit_enabled(&request.plugin)
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            let digest = admitted.manifest_digest();
            let deadline = Arc::new(OnceLock::<Instant>::new());
            let sink_deadline = deadline.clone();
            let sink_cancel = cancel.clone();
            let sink = Arc::new(move |line: &[u8]| {
                let mut record = line.to_vec();
                let mut delay = Duration::from_millis(1);
                loop {
                    if sink_cancel.is_cancelled()
                        || sink_deadline
                            .get()
                            .is_some_and(|deadline| Instant::now() >= *deadline)
                    {
                        return false;
                    }
                    match records.try_send(record) {
                        Ok(()) => return true,
                        Err(mpsc::error::TrySendError::Closed(_)) => return false,
                        Err(mpsc::error::TrySendError::Full(value)) => {
                            record = value;
                            std::thread::sleep(delay);
                            delay = (delay * 2).min(Duration::from_millis(10));
                        }
                    }
                }
            });
            let scopes = admitted
                .manifest()
                .events()
                .iter()
                .find(|event| event.name == request.hook)
                .ok_or(PluginLaunchError::EntryUnavailable)?
                .host_scopes
                .clone();
            let authorize =
                |path: &std::path::Path| (self.authorizer)(&request.plugin, path, &scopes);
            let launcher = PluginLauncher::new(
                &self.registry,
                &stores,
                &self.admission,
                &self.host,
                &authorize,
            );
            runtime.block_on(launcher.run_event_stream_inner(
                store,
                &request.plugin,
                &request.hook,
                &request.payload,
                digest,
                EventStreamOptions {
                    arguments: &request.arguments,
                    caller_ceiling: ScopeSet::default(),
                    request: request.grant,
                    max_run: request.max_run,
                    max_line_bytes: request.max_line_bytes,
                    on_line: sink,
                },
                cancel,
                Some(&deadline),
            ))
        })
        .await
        .map_err(|_| PluginLaunchError::ProcessFailed)?
    }
}
