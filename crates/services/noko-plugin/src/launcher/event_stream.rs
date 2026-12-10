//! Admitted event-stream execution.
use super::{
    Entry, InvocationEntry, ManifestEntry, PluginLaunchError, PluginLaunchOptions, PluginLauncher,
    PluginWorkflowPaths, SandboxMode, ScopeSet, environment,
};
use crate::{
    lifecycle::PluginLifecycle,
    manifest::{EventMode, NetworkGrant, PluginId},
    registry::{ManifestDigest, PluginStore},
};
use noko_sandbox::{NetworkPolicy, PluginStreamOutput};
use std::{collections::BTreeSet, time::Duration};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

/// Permissions and values requested for a stream invocation.
pub struct EventGrantRequest {
    pub network: NetworkPolicy,
    pub environment: Vec<(String, Zeroizing<String>)>,
}
/// Limits and recipient of one event stream.
pub struct EventStreamOptions<'a> {
    pub arguments: &'a [String],
    pub caller_ceiling: ScopeSet,
    pub request: EventGrantRequest,
    pub max_run: Duration,
    pub max_line_bytes: usize,
    pub on_line: super::JsonlLineSink,
}
/// Reason the stream ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamEnd {
    Exited,
    Deadline,
}
/// Status and framing statistics of a stream.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamExit {
    pub exit_code: i32,
    pub signaled: bool,
    pub records: u64,
    pub discarded_oversized: u64,
    pub end: StreamEnd,
}

impl PluginLauncher<'_> {
    /// Run an admitted streaming hook bound to its manifest digest.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_event_stream_for_digest(
        &self,
        store: &PluginStore,
        plugin: &PluginId,
        hook: &str,
        source_payload: &serde_json::Value,
        digest: ManifestDigest,
        options: EventStreamOptions<'_>,
        cancel: CancellationToken,
    ) -> Result<StreamExit, PluginLaunchError> {
        self.run_event_stream_inner(
            store,
            plugin,
            hook,
            source_payload,
            digest,
            options,
            cancel,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn run_event_stream_inner(
        &self,
        store: &PluginStore,
        plugin: &PluginId,
        hook: &str,
        source_payload: &serde_json::Value,
        digest: ManifestDigest,
        options: EventStreamOptions<'_>,
        cancel: CancellationToken,
        sink_deadline: Option<&std::sync::OnceLock<std::time::Instant>>,
    ) -> Result<StreamExit, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        let started = Instant::now();
        if !self
            .stores
            .iter()
            .any(|registered| std::ptr::eq(*registered, store))
        {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        let lifecycle = PluginLifecycle::new(store, self.admission);
        let admitted = lifecycle
            .admit_enabled(plugin)
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        if digest != admitted.manifest_digest() {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        let manifest = admitted.manifest();
        let event = manifest
            .events()
            .iter()
            .find(|event| event.name == hook && event.mode == EventMode::Stream)
            .ok_or(PluginLaunchError::EntryUnavailable)?;
        if options.request.network == NetworkPolicy::EgressAllowed
            && event.network != NetworkGrant::Egress
        {
            return Err(PluginLaunchError::GrantDenied);
        }
        let mut names = BTreeSet::new();
        if options
            .request
            .environment
            .iter()
            .any(|(name, _)| !event.env.contains(name) || !names.insert(name))
        {
            return Err(PluginLaunchError::GrantDenied);
        }
        if !(1..=16 * 1024 * 1024).contains(&options.max_line_bytes) || options.max_run.is_zero() {
            return Err(PluginLaunchError::InvalidInput);
        }
        let deadline = started
            .checked_add(
                options
                    .max_run
                    .min(Duration::from_secs(event.effective_timeout_seconds())),
            )
            .ok_or(PluginLaunchError::InvalidInput)?;
        if let Some(sink_deadline) = sink_deadline {
            let _ = sink_deadline.set(deadline.into_std());
        }
        let pin = admitted
            .event(hook)
            .ok_or(PluginLaunchError::EntryUnavailable)?;
        let payload = serde_json::json!({"event_name":"source.stream", "payload":source_payload});
        let entry = Entry {
            registration: InvocationEntry::for_manifest(manifest, ManifestEntry::Event(hook))
                .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            executable: pin.path().to_owned(),
            identity: pin.identity(),
            fixed_args: event.args.clone(),
            mode: SandboxMode::Auto,
            timeout_seconds: Some(event.effective_timeout_seconds()),
            root: admitted.root_path().to_owned(),
            storage: store.paths(plugin),
            event: Some(environment::event_payload(&payload)?),
            build_runtime: None,
            build_digest: None,
        };
        let launch_options = PluginLaunchOptions {
            arguments: options.arguments,
            timeout: options.max_run,
            workflow_session_id: None,
            caller_ceiling: options.caller_ceiling,
            workflow_paths: PluginWorkflowPaths::default(),
            network: options.request.network,
        };
        let cancel = cancel.child_token();
        let _guard = cancel.clone().drop_guard();
        let prepared = self
            .prepare_entry_launch(&entry, launch_options, None, started, cancel, || {
                admitted
                    .require_current()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?;
                let current = lifecycle
                    .admit_enabled(plugin)
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?;
                if current.root_path() != admitted.root_path()
                    || current.manifest_digest() != admitted.manifest_digest()
                {
                    return Err(PluginLaunchError::EntryUnavailable);
                }
                Ok(())
            })
            .await?;
        let super::PreparedEntry {
            prepared,
            #[cfg(target_os = "macos")]
            staged,
            variables,
            deadline,
            cancel,
            registration,
        } = prepared;
        if !environment::grants_disjoint(&variables, &options.request.environment) {
            return Err(PluginLaunchError::GrantDenied);
        }
        let permit = (self.authorizer)(&entry.executable)?;
        let lease = self
            .registry
            .issue(registration, Instant::now().into_std())
            .map_err(|_| PluginLaunchError::CredentialUnavailable)?;
        let output = PluginStreamOutput {
            sink: options.on_line,
            max_line_bytes: options.max_line_bytes,
        };
        let registry = self.registry.clone();
        tokio::spawn(async move {
            let _permit = permit;
            #[cfg(target_os = "macos")]
            let _staged = staged;
            super::supervise::run_stream(
                registry,
                lease,
                prepared,
                variables,
                options.request.environment,
                output,
                cancel,
                deadline,
            )
            .await
        })
        .await
        .map_err(|_| PluginLaunchError::ProcessFailed)?
    }
}
