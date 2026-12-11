//! Host-backed plugin GraphQL domain.
use async_graphql::{Context, Object, SimpleObject, async_trait::async_trait};
use noko_plugin::{
    auth::{AuthenticatedPluginInvocation, PluginAuthorizationError, PluginHostOperation},
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::{PluginLaunchHost, PluginLaunchOptions, PluginLauncher},
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::PluginId,
    registry::PluginStore,
};
use std::{
    sync::Arc,
    time::{Duration, Instant, SystemTime},
};

/// Authenticated transport identity supplied by the host.
#[derive(Clone)]
pub enum PluginPrincipal {
    /// A principal authenticated by the ordinary host policy.
    Host,
    /// A live invocation credential; authorization is rechecked for every operation.
    Invocation(AuthenticatedPluginInvocation),
}

#[derive(Debug, thiserror::Error)]
#[error("authentication_required")]
pub(crate) struct InvocationDispatchExpired;

fn authorize_dispatch(
    principal: &PluginPrincipal,
    operation: PluginHostOperation<'_>,
) -> async_graphql::Result<()> {
    if let PluginPrincipal::Invocation(invocation) = principal {
        invocation
            .authorize(operation, Instant::now())
            .map_err(|error| match error {
                PluginAuthorizationError::Unauthorized => {
                    async_graphql::Error::new_with_source(InvocationDispatchExpired)
                }
                PluginAuthorizationError::Forbidden => {
                    async_graphql::Error::new("plugin operation unavailable")
                }
            })?;
    }
    Ok(())
}

/// Safe plugin metadata; source paths, arguments and credentials are not exposed.
#[derive(Clone, SimpleObject)]
pub struct Plugin {
    pub id: String,
    pub enabled: bool,
    pub actions: Vec<String>,
    pub events: Vec<String>,
    pub startup: Vec<String>,
    pub logs: Vec<PluginLogEntry>,
}

/// A bounded, structured log projection. Arbitrary plugin text is not trusted.
#[derive(Clone, SimpleObject)]
pub struct PluginLogEntry {
    pub level: String,
    pub message: String,
}

/// Result of a plugin operation without untrusted subprocess output.
#[derive(SimpleObject)]
pub struct PluginResult {
    pub accepted: bool,
    pub plugin: Option<Plugin>,
    pub error: Option<String>,
    pub exit_code: Option<i32>,
    pub signaled: Option<bool>,
    pub truncated: Option<bool>,
}

/// Trusted process status only; stdout and stderr are deliberately omitted.
pub struct PluginActionResult {
    pub exit_code: i32,
    pub signaled: bool,
    pub truncated: bool,
}

impl PluginResult {
    fn failure() -> Self {
        Self {
            accepted: false,
            plugin: None,
            error: Some("plugin operation unavailable".into()),
            exit_code: None,
            signaled: None,
            truncated: None,
        }
    }
}

/// Failure of a plugin operation without exposing private data.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PluginError;

/// Host-provided plugin operations.
#[async_trait]
pub trait PluginProvider: Send + Sync + 'static {
    async fn list(&self, principal: &PluginPrincipal) -> Result<Vec<Plugin>, PluginError>;
    async fn get(&self, principal: &PluginPrincipal, id: &str) -> Result<Plugin, PluginError>;
    async fn set_enabled(
        &self,
        principal: &PluginPrincipal,
        id: &str,
        enabled: bool,
    ) -> Result<Plugin, PluginError>;
    async fn run(
        &self,
        principal: &PluginPrincipal,
        id: &str,
        action: &str,
        workflow: &str,
        arguments: &[String],
    ) -> Result<PluginActionResult, PluginError>;
}

/// Actual filesystem-backed host adapter. Stores and admission are supplied by the host.
pub struct HostPluginProvider {
    stores: Vec<PluginStore>,
    admission: PluginAdmission,
    invocations: PluginInvocationRegistry,
    host: PluginLaunchHost,
}
impl HostPluginProvider {
    pub fn new(
        stores: Vec<PluginStore>,
        admission: PluginAdmission,
        invocations: PluginInvocationRegistry,
        host: PluginLaunchHost,
    ) -> Self {
        Self {
            stores,
            admission,
            invocations,
            host,
        }
    }
    fn authorize(
        principal: &PluginPrincipal,
        operation: PluginHostOperation<'_>,
    ) -> Result<Option<ScopeSet>, PluginError> {
        if let PluginPrincipal::Invocation(invocation) = principal {
            let context = invocation
                .authorize(operation, Instant::now())
                .map_err(|_| PluginError)?;
            return Ok(Some(context.effective_scopes().clone()));
        }
        Ok(None)
    }
    fn find(&self, id: &PluginId) -> Result<(&PluginStore, bool), PluginError> {
        let mut found = None;
        for store in &self.stores {
            let snapshot = store.read().map_err(|_| PluginError)?;
            if let Some(record) = snapshot.get(id) {
                if found.is_some() {
                    return Err(PluginError);
                }
                found = Some((store, record.enabled()));
            }
        }
        found.ok_or(PluginError)
    }
    fn project(
        &self,
        store: &PluginStore,
        id: &PluginId,
        enabled: bool,
    ) -> Result<Plugin, PluginError> {
        // Disabled registrations are still shown, but metadata must be admitted and bound to its recorded digest.
        let record = store
            .read()
            .map_err(|_| PluginError)?
            .get(id)
            .cloned()
            .ok_or(PluginError)?;
        let admitted = self
            .admission
            .admit(record.root_path())
            .map_err(|_| PluginError)?;
        if admitted.manifest().id() != id || admitted.manifest_digest() != record.manifest_digest()
        {
            return Err(PluginError);
        }
        admitted.require_current().map_err(|_| PluginError)?;
        let manifest = admitted.manifest();
        Ok(Plugin {
            id: id.as_str().to_owned(),
            enabled,
            actions: manifest
                .actions()
                .iter()
                .map(|a| a.name.clone())
                .take(256)
                .collect(),
            events: manifest
                .events()
                .iter()
                .map(|a| a.name.clone())
                .take(256)
                .collect(),
            startup: manifest
                .startup()
                .iter()
                .map(|a| a.name.clone())
                .take(256)
                .collect(),
            logs: log_tail(store, id),
        })
    }
}

fn log_tail(store: &PluginStore, id: &PluginId) -> Vec<PluginLogEntry> {
    let Ok(root) = noko_fsafe::Root::open(store.path(), true, None) else {
        return Vec::new();
    };
    let Ok((bytes, partial)) =
        root.read_file_tail(&format!("logs/{}/plugin.jsonl", id.as_str()), 1024 * 1024)
    else {
        return Vec::new();
    };
    let bytes = if partial {
        match bytes.iter().position(|byte| *byte == b'\n') {
            Some(end) => &bytes[end + 1..],
            None => return Vec::new(),
        }
    } else {
        &bytes[..]
    };
    let entries: Vec<_> = bytes
        .split(|byte| *byte == b'\n')
        .rev()
        .filter_map(|line| {
            let value: serde_json::Value = serde_json::from_slice(line).ok()?;
            let level = value.get("level")?.as_str()?;
            let level = match level {
                "trace" | "debug" | "info" | "warn" | "error" => level,
                _ => "unknown",
            };
            Some(PluginLogEntry {
                level: level.into(),
                message: "[REDACTED]".into(),
            })
        })
        .take(64)
        .collect();
    entries.into_iter().rev().collect()
}
#[async_trait]
impl PluginProvider for HostPluginProvider {
    async fn list(&self, principal: &PluginPrincipal) -> Result<Vec<Plugin>, PluginError> {
        // Listing every plugin is an owner operation; invocation principals cannot enumerate others.
        Self::authorize(principal, PluginHostOperation::OwnerControl)?;
        let mut items = Vec::new();
        for store in &self.stores {
            let snapshot = store.read().map_err(|_| PluginError)?;
            for record in snapshot.records() {
                if items.len() == 256 {
                    return Err(PluginError);
                }
                let (selected, enabled) = self.find(record.id())?;
                items.push(self.project(selected, record.id(), enabled)?);
            }
        }
        Ok(items)
    }
    async fn get(&self, principal: &PluginPrincipal, id: &str) -> Result<Plugin, PluginError> {
        let id = PluginId::parse(id).map_err(|_| PluginError)?;
        Self::authorize(
            principal,
            PluginHostOperation::Scoped {
                required_scope: "plugin:read",
                target_plugin: Some(&id),
            },
        )?;
        let (store, enabled) = self.find(&id)?;
        self.project(store, &id, enabled)
    }
    async fn set_enabled(
        &self,
        principal: &PluginPrincipal,
        id: &str,
        enabled: bool,
    ) -> Result<Plugin, PluginError> {
        Self::authorize(principal, PluginHostOperation::OwnerControl)?;
        let id = PluginId::parse(id).map_err(|_| PluginError)?;
        let (store, _) = self.find(&id)?;
        let lifecycle = PluginLifecycle::new(store, &self.admission);
        if enabled {
            lifecycle.enable(&id, SystemTime::now().into())
        } else {
            lifecycle.disable(&id, SystemTime::now().into())
        }
        .map_err(|_| PluginError)?;
        self.project(store, &id, enabled).or_else(|_| {
            if enabled {
                return Err(PluginError);
            }
            Ok(Plugin {
                id: id.as_str().to_owned(),
                enabled: false,
                actions: Vec::new(),
                events: Vec::new(),
                startup: Vec::new(),
                logs: Vec::new(),
            })
        })
    }
    async fn run(
        &self,
        principal: &PluginPrincipal,
        id: &str,
        action: &str,
        workflow: &str,
        arguments: &[String],
    ) -> Result<PluginActionResult, PluginError> {
        let id = PluginId::parse(id).map_err(|_| PluginError)?;
        let ceiling = Self::authorize(
            principal,
            PluginHostOperation::Scoped {
                required_scope: "plugin:run",
                target_plugin: Some(&id),
            },
        )?;
        if !workflow.starts_with("noko/") {
            return Err(PluginError);
        }
        let stores: Vec<_> = self.stores.iter().collect();
        let resolver = noko_plugin::resolution::PluginResolver::new(&stores, &self.admission);
        let noko_plugin::resolution::ResolvedWorkflowAction::External(resolved) =
            resolver.resolve(workflow).map_err(|_| PluginError)?
        else {
            return Err(PluginError);
        };
        if resolved.plugin_id() != &id || resolved.action_name() != action {
            return Err(PluginError);
        }
        let policy = noko_adapter::workflow_plugin::pinned_policy::PinnedLaunchPolicy::new(
            &self.host.app_root,
            &stores,
            &id,
            resolved.pinned_executable(),
            noko_adapter::workflow_plugin::pinned_policy::required_tier(
                resolved.declared_host_scopes(),
                false,
            )
            .map_err(|_| PluginError)?,
        )
        .map_err(|_| PluginError)?;
        let authorize = |path: &std::path::Path| {
            policy
                .authorize(path)
                .map(|permit| Box::new(permit) as Box<dyn Send>)
                .map_err(|_| noko_plugin::launcher::PluginLaunchError::EntryUnavailable)
        };
        let launcher = PluginLauncher::new(
            &self.invocations,
            &stores,
            &self.admission,
            &self.host,
            &authorize,
        );
        let mut options = PluginLaunchOptions::isolated(Duration::from_secs(30));
        options.arguments = arguments;
        if let Some(ceiling) = ceiling {
            options.caller_ceiling = ceiling;
        }
        let result = launcher
            .run_action_for(workflow, &id, action, options, Default::default())
            .await
            .map_err(|_| PluginError)?;
        Ok(PluginActionResult {
            exit_code: result.exit_code,
            signaled: result.signaled,
            truncated: result.truncated,
        })
    }
}

pub(crate) struct PluginQuery(pub Arc<dyn PluginProvider>);
#[Object]
impl PluginQuery {
    async fn plugins(&self, ctx: &Context<'_>) -> async_graphql::Result<Vec<Plugin>> {
        authorize_dispatch(
            ctx.data::<PluginPrincipal>()?,
            PluginHostOperation::OwnerControl,
        )?;
        self.0
            .list(ctx.data::<PluginPrincipal>()?)
            .await
            .map_err(|_| "plugin operation unavailable".into())
    }
    async fn plugin(&self, ctx: &Context<'_>, id: String) -> async_graphql::Result<Plugin> {
        let target = PluginId::parse(&id).map_err(|_| "plugin operation unavailable")?;
        authorize_dispatch(
            ctx.data::<PluginPrincipal>()?,
            PluginHostOperation::Scoped {
                required_scope: "plugin:read",
                target_plugin: Some(&target),
            },
        )?;
        self.0
            .get(ctx.data::<PluginPrincipal>()?, &id)
            .await
            .map_err(|_| "plugin operation unavailable".into())
    }
}
pub(crate) struct PluginMutation(pub Arc<dyn PluginProvider>);
#[Object]
impl PluginMutation {
    async fn enable_plugin(
        &self,
        ctx: &Context<'_>,
        id: String,
    ) -> async_graphql::Result<PluginResult> {
        self.change(ctx, id, true).await
    }
    async fn disable_plugin(
        &self,
        ctx: &Context<'_>,
        id: String,
    ) -> async_graphql::Result<PluginResult> {
        self.change(ctx, id, false).await
    }
    async fn run_plugin_action(
        &self,
        ctx: &Context<'_>,
        id: String,
        action: String,
        workflow: String,
        arguments: Option<Vec<String>>,
    ) -> async_graphql::Result<PluginResult> {
        let target = PluginId::parse(&id).map_err(|_| "plugin operation unavailable")?;
        authorize_dispatch(
            ctx.data::<PluginPrincipal>()?,
            PluginHostOperation::Scoped {
                required_scope: "plugin:run",
                target_plugin: Some(&target),
            },
        )?;
        let result = self
            .0
            .run(
                ctx.data::<PluginPrincipal>()?,
                &id,
                &action,
                &workflow,
                &arguments.unwrap_or_default(),
            )
            .await;
        Ok(match result {
            Ok(result) => PluginResult {
                accepted: true,
                plugin: None,
                error: None,
                exit_code: Some(result.exit_code),
                signaled: Some(result.signaled),
                truncated: Some(result.truncated),
            },
            Err(PluginError) => PluginResult::failure(),
        })
    }
}
impl PluginMutation {
    async fn change(
        &self,
        ctx: &Context<'_>,
        id: String,
        enabled: bool,
    ) -> async_graphql::Result<PluginResult> {
        authorize_dispatch(
            ctx.data::<PluginPrincipal>()?,
            PluginHostOperation::OwnerControl,
        )?;
        Ok(
            match self
                .0
                .set_enabled(ctx.data::<PluginPrincipal>()?, &id, enabled)
                .await
            {
                Ok(plugin) => PluginResult {
                    accepted: true,
                    plugin: Some(plugin),
                    error: None,
                    exit_code: None,
                    signaled: None,
                    truncated: None,
                },
                Err(PluginError) => PluginResult::failure(),
            },
        )
    }
}
