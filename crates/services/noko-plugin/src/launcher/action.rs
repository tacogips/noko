//! Authorization and execution for manifest actions.

use super::*;

impl PluginLauncher<'_> {
    pub(super) fn check_authorized(
        &self,
        action: &ResolvedAction,
        authorized: &AuthorizedAction<'_>,
    ) -> Result<(), PluginLaunchError> {
        authorized
            .resolved
            .require_current()
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        if authorized.resolved.workflow_id() != authorized.workflow
            || authorized.resolved.plugin_id() != authorized.plugin
            || authorized.resolved.action_name() != authorized.action
            || authorized.resolved.pinned_executable() != authorized.executable
            || action.executable_identity() != authorized.resolved.executable_identity()
            || action.plugin_root() != authorized.resolved.plugin_root()
            // Storage paths identify the winning store: another scope linking
            // the same source must not inherit this authorization.
            || action.storage_paths() != authorized.resolved.storage_paths()
            || action.workflow_id() != authorized.workflow
            || action.plugin_id() != authorized.plugin
            || action.action_name() != authorized.action
            || action.pinned_executable() != authorized.executable
        {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        let digest =
            crate::registry::ManifestDigest::try_from(authorized.manifest_digest.to_owned())
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        // Only the winning store is consulted. Like the resolver, this takes
        // the first handle listed for its path.
        let store = self
            .stores
            .iter()
            .find(|store| store.paths(authorized.plugin) == *action.storage_paths())
            .ok_or(PluginLaunchError::EntryUnavailable)?;
        let snapshot = store
            .read()
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        let record = snapshot
            .get(authorized.plugin)
            .ok_or(PluginLaunchError::EntryUnavailable)?;
        if record.root_path() != action.plugin_root()
            || !record.enabled()
            || record.manifest_digest() != digest
        {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        let admitted = PluginLifecycle::new(store, self.admission)
            .admit_enabled(authorized.plugin)
            .map_err(|_| PluginLaunchError::EntryUnavailable)?;
        if admitted.manifest().version().to_string() != authorized.version
            || admitted.manifest_digest() != digest
            || admitted
                .action(authorized.action)
                .is_none_or(|entry| entry.path() != authorized.executable)
        {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        admitted
            .require_current()
            .map_err(|_| PluginLaunchError::EntryUnavailable)
    }

    pub(super) async fn run_action_matching(
        &self,
        workflow: &str,
        expected: Option<(&PluginId, &str)>,
        authorized: Option<&AuthorizedAction<'_>>,
        options: PluginLaunchOptions<'_>,
        stdin: Option<&[u8]>,
        cancel: CancellationToken,
    ) -> Result<PluginProcessOutput, PluginLaunchError> {
        if cancel.is_cancelled() {
            return Err(PluginLaunchError::Cancelled);
        }
        if stdin.is_some_and(|bytes| bytes.len() > MAX_ACTION_STDIN_BYTES) {
            return Err(PluginLaunchError::InvalidInput);
        }
        let started = Instant::now();
        let resolver = PluginResolver::new(self.stores, self.admission);
        let resolve_action = |id: &str| {
            if authorized.is_some() {
                resolver.resolve_manifest_action(id)
            } else {
                resolver.resolve(id)
            }
        };
        let Ok(ResolvedWorkflowAction::External(action)) = resolve_action(workflow) else {
            return Err(PluginLaunchError::EntryUnavailable);
        };
        if expected.is_some_and(|(plugin, name)| {
            action.plugin_id() != plugin
                || action.action_name() != name
                || action.workflow_id() != workflow
        }) {
            return Err(PluginLaunchError::EntryUnavailable);
        }
        if let Some(authorized) = authorized {
            self.check_authorized(&action, authorized)?;
        }
        let entry = Entry {
            registration: InvocationEntry::for_resolved_action(&action),
            executable: action.pinned_executable().to_owned(),
            identity: action.executable_identity(),
            fixed_args: action.fixed_args().to_vec(),
            mode: action.sandbox_mode(),
            timeout_seconds: Some(action.effective_timeout_seconds()),
            root: action.plugin_root().to_owned(),
            storage: action.storage_paths().clone(),
            event: None,
            build_runtime: None,
            build_digest: None,
        };
        self.launch(entry, options, stdin, started, cancel, || {
            action
                .require_current()
                .map_err(|_| PluginLaunchError::EntryUnavailable)?;
            let Ok(ResolvedWorkflowAction::External(current)) =
                resolve_action(action.workflow_id())
            else {
                return Err(PluginLaunchError::EntryUnavailable);
            };
            if action.pinned_executable() != current.pinned_executable()
                || action.executable_identity() != current.executable_identity()
                || action.storage_paths() != current.storage_paths()
                || action.plugin_id() != current.plugin_id()
                || action.action_name() != current.action_name()
                || action.fixed_args() != current.fixed_args()
                || action.declared_host_scopes() != current.declared_host_scopes()
                || action.sandbox_mode() != current.sandbox_mode()
                || action.timeout_seconds() != current.timeout_seconds()
            {
                return Err(PluginLaunchError::EntryUnavailable);
            }
            if let Some(authorized) = authorized {
                self.check_authorized(&current, authorized)?;
            }
            self.check_pinned_digest(
                action.plugin_id(),
                action.pinned_executable(),
                action
                    .executable_digest()
                    .map_err(|_| PluginLaunchError::EntryUnavailable)?,
            )
        })
        .await
    }
}
