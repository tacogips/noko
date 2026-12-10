//! Supervision of an admitted Webhooky event stream.
use super::{
    registry::EventSource,
    webhooky::WebhookyIngest,
    webhooky_supervise::{NextStep, next_step},
};
use crate::{EventDispatcher, EventError, EventRule};
use noko_plugin::launcher::{
    EventGrantRequest, EventPluginHost, EventStreamRequest, PluginLaunchError, StreamExit,
};
use std::{future::Future, pin::Pin, sync::Arc, time::Duration};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

/// Injectable event-stream launch interface.
pub trait EventStreamRunner: Send + Sync {
    fn run(
        &self,
        request: EventStreamRequest,
        records: mpsc::Sender<Vec<u8>>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StreamExit, PluginLaunchError>> + Send>>;
}
impl EventStreamRunner for Arc<EventPluginHost> {
    fn run(
        &self,
        request: EventStreamRequest,
        records: mpsc::Sender<Vec<u8>>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StreamExit, PluginLaunchError>> + Send>> {
        Box::pin(self.clone().run_event_stream(request, records, cancel))
    }
}
/// A relay source using a bounded confined plugin stream.
pub struct WebhookySource {
    pub id: String,
    pub fetch_uuid: String,
    pub plugin: noko_plugin::manifest::PluginId,
    pub hook: String,
    pub environment: Vec<(String, Zeroizing<String>)>,
    pub network: bool,
    pub include_fetched: bool,
    pub read_only: bool,
    pub receipts: Option<Arc<crate::receipts::ReceiptLog>>,
    pub event_root: Option<std::path::PathBuf>,
    pub runner: Arc<dyn EventStreamRunner>,
}
impl std::fmt::Debug for WebhookySource {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WebhookySource")
            .field("id", &self.id)
            .field(
                "environment",
                &self
                    .environment
                    .iter()
                    .map(|(name, _)| name)
                    .collect::<Vec<_>>(),
            )
            .finish_non_exhaustive()
    }
}
impl EventSource for WebhookySource {
    fn run(
        self: Arc<Self>,
        rules: Vec<EventRule>,
        dispatcher: Arc<dyn EventDispatcher>,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), EventError>> + Send>> {
        Box::pin(async move {
            let mut ingest = WebhookyIngest::new(self.id.clone(), self.include_fetched)
                .with_receipts(self.receipts.clone());
            if let Some(root) = &self.event_root {
                ingest = ingest.with_persistence(root, self.receipts.clone())?;
            }
            let mut backoff = Duration::from_secs(1);
            loop {
                if cancel.is_cancelled() {
                    return Ok(());
                }
                let request = EventStreamRequest {
                    plugin: self.plugin.clone(),
                    hook: self.hook.clone(),
                    payload: serde_json::json!({"source_id": self.id, "kind": "webhooky"}),
                    arguments: vec!["--fetch-uuid".into(), self.fetch_uuid.clone()],
                    grant: EventGrantRequest {
                        network: if self.network {
                            noko_sandbox::NetworkPolicy::EgressAllowed
                        } else {
                            noko_sandbox::NetworkPolicy::Denied
                        },
                        environment: self.environment.clone(),
                    },
                    max_run: Duration::from_secs(24 * 60 * 60),
                    max_line_bytes: 9 * 1024 * 1024,
                };
                let (send, mut receive) = mpsc::channel(8);
                let child = cancel.child_token();
                let run = self.runner.run(request, send, child.clone());
                tokio::pin!(run);
                let start = tokio::time::Instant::now();
                let mut productive = false;
                let mut channel_open = true;
                let exit = loop {
                    tokio::select! {
                        biased;
                        () = cancel.cancelled() => { child.cancel(); eprintln!("webhooky: {} queued records dropped at shutdown", receive.len()); return Ok(()); }
                        line = receive.recv(), if channel_open => match line {
                            Some(line) => { productive = true; if ingest.ingest(&line, self.read_only, &rules, dispatcher.as_ref()).await.is_err() { eprintln!("webhooky record rejected"); } }
                            None => channel_open = false,
                        },
                        result = &mut run => break result,
                    }
                };
                while let Ok(line) = receive.try_recv() {
                    if cancel.is_cancelled() {
                        eprintln!(
                            "webhooky: {} queued records dropped at shutdown",
                            receive.len() + 1
                        );
                        return Ok(());
                    }
                    productive = true;
                    if ingest
                        .ingest(&line, self.read_only, &rules, dispatcher.as_ref())
                        .await
                        .is_err()
                    {
                        eprintln!("webhooky record rejected");
                    }
                }
                if cancel.is_cancelled() {
                    eprintln!("webhooky: 0 queued records dropped at shutdown");
                    return Ok(());
                }
                match next_step(
                    &exit,
                    productive || start.elapsed() >= Duration::from_secs(60),
                    &mut backoff,
                ) {
                    NextStep::Stop => return Ok(()),
                    NextStep::RestartNow => {}
                    NextStep::RestartAfter(delay) => {
                        tokio::select! { () = cancel.cancelled() => return Ok(()), () = tokio::time::sleep(delay) => {} }
                    }
                    NextStep::FailClosed(reason) => return Err(EventError::Invalid(reason.into())),
                }
            }
        })
    }
}
