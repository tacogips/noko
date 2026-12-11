//! Trusted, per-workflow composition of the implemented built-in families.
use std::{collections::BTreeSet, path::PathBuf, sync::Arc, time::Duration};

use noko_clock::Clock;
use noko_memory::{
    cache::CacheStore,
    kvstore::KvStore,
    store::{MemoryStore, records::RecordQueryLimits},
};
use noko_publicweb::{
    browser::{BrowserBridge, GuardedFetch},
    discovery::providers::Provider,
};
use noko_registry::routine::Activator;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;

use super::{
    AuthenticatedOwner, BuiltinWorkflow,
    cache::CacheBuiltinWorkflow,
    data::{DataBuiltinWorkflow, DataConfigProvider},
    discovery::{DiscoveryBuiltinWorkflow, DiscoveryCredentials, FixedExa},
    kv::KvBuiltinWorkflow,
    memory::MemoryBuiltinWorkflow,
    persona_memory::{PersonaMemoryBuiltin, PersonaMemoryGrant},
    public_web::PublicWebBuiltinWorkflow,
    routine::{BotLookup, RoutineBuiltinWorkflow},
};
use crate::write_intent::WriteIntentBuiltinWorkflow;

/// A host-state directory scoped to an authenticated owner.
#[derive(Clone, Debug)]
pub struct OwnerRoot(PathBuf);

impl OwnerRoot {
    /// Create the private storage root for a nonempty authenticated identity.
    pub fn new(
        root: &std::path::Path,
        owner: &AuthenticatedOwner,
    ) -> Result<Self, noko_fsafe::FsafeError> {
        let path = root
            .join(".noko/host-state/owners")
            .join(noko_memory::digest::sha256_hex(owner.as_str().as_bytes()));
        noko_fsafe::ensure_private_dir(&path, &Default::default())?;
        Ok(Self(path))
    }

    /// The owner-scoped physical directory.
    pub fn as_path(&self) -> &std::path::Path {
        &self.0
    }
}

/// KV storage bound to an owner root.
#[derive(Clone)]
pub struct OwnerKvStore(KvStore);
impl OwnerKvStore {
    /// Open owner-scoped KV storage.
    pub fn new(root: &OwnerRoot, store_id: &str) -> Result<Self, noko_memory::kvstore::KvError> {
        KvStore::new(root.as_path(), store_id).map(Self)
    }
}
impl std::ops::Deref for OwnerKvStore {
    type Target = KvStore;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}
/// Cache storage bound to an owner root.
#[derive(Clone)]
pub struct OwnerCacheStore(CacheStore);
impl OwnerCacheStore {
    /// Create owner-scoped cache storage.
    pub fn new(root: &OwnerRoot) -> Self {
        Self(CacheStore::new(root.as_path()))
    }
}
impl std::ops::Deref for OwnerCacheStore {
    type Target = CacheStore;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}
/// Memory storage bound to an owner root.
pub struct OwnerMemoryStore<'a>(MemoryStore<'a>);
impl<'a> OwnerMemoryStore<'a> {
    /// Create owner-scoped memory storage.
    pub fn new(root: &OwnerRoot, clock: &'a dyn Clock) -> Self {
        Self(MemoryStore::new(root.as_path(), clock))
    }
}
impl<'a> std::ops::Deref for OwnerMemoryStore<'a> {
    type Target = MemoryStore<'a>;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

/// All authority and provider dependencies are supplied by the host, never by node input.
pub struct BuiltinHost<'a, F, B> {
    pub workflow_id: WorkflowId,
    pub data_config: &'a dyn DataConfigProvider,
    pub owner_root: OwnerRoot,
    pub kv_store_id: String,
    pub kv_scopes: BTreeSet<String>,
    pub cache_scopes: BTreeSet<String>,
    pub maintenance_cache_ids: BTreeSet<String>,
    pub allowed_memories: BTreeSet<String>,
    /// Explicit host-selected bot and conversation scope.
    pub persona_memory: Option<PersonaMemoryGrant>,
    pub memory_query_limits: RecordQueryLimits,
    pub default_node_id: Option<String>,
    pub routines_enabled: bool,
    pub activator: Option<Arc<dyn Activator + Send + Sync>>,
    pub bot_exists: Option<Arc<BotLookup>>,
    pub intent_root: PathBuf,
    pub intent_store_id: String,
    pub intent_scope: String,
    pub clock: &'a dyn Clock,
    pub fetcher: &'a F,
    pub browser: &'a B,
    pub discovery_providers: &'a [Provider],
    pub discovery_credentials: Option<&'a dyn DiscoveryCredentials>,
    pub web_timeout_ceiling: Duration,
}

/// Owned trusted dependencies for a workflow-bound host.
pub struct OwnedBuiltinHost<F, B> {
    pub workflow_id: WorkflowId,
    pub data_config: Arc<dyn DataConfigProvider>,
    pub owner_root: OwnerRoot,
    pub kv_store_id: String,
    pub kv_scopes: BTreeSet<String>,
    pub cache_scopes: BTreeSet<String>,
    pub maintenance_cache_ids: BTreeSet<String>,
    pub allowed_memories: BTreeSet<String>,
    /// Explicit host-selected bot and conversation scope.
    pub persona_memory: Option<PersonaMemoryGrant>,
    pub memory_query_limits: RecordQueryLimits,
    pub default_node_id: Option<String>,
    pub intent_root: PathBuf,
    pub intent_store_id: String,
    pub intent_scope: String,
    pub clock: Arc<dyn Clock>,
    pub fetcher: F,
    pub browser: B,
    pub discovery_providers: Vec<Provider>,
    pub discovery_credentials: Option<Arc<dyn DiscoveryCredentials + Send>>,
    pub web_timeout_ceiling: Duration,
}

/// Stateless handlers available when no owner-bound storage is present.
pub struct OwnedStatelessBuiltinHost<F, B> {
    pub workflow_id: WorkflowId,
    pub data_config: Arc<dyn DataConfigProvider>,
    pub clock: Arc<dyn Clock>,
    pub fetcher: F,
    pub browser: B,
    pub discovery_providers: Vec<Provider>,
    pub discovery_credentials: Option<Arc<dyn DiscoveryCredentials + Send>>,
    pub web_timeout_ceiling: Duration,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}
impl<F: GuardedFetch + Sync + Send, B: BrowserBridge + Sync + Send> BuiltinWorkflow
    for OwnedStatelessBuiltinHost<F, B>
{
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if workflow_id != &self.workflow_id {
                return Err(AdapterError("invalid or unauthorized workflow".into()));
            }
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            let fixed_exa = self
                .discovery_credentials
                .as_deref()
                .map(|credentials| FixedExa {
                    credentials: credentials as &dyn DiscoveryCredentials,
                });
            let discovery = DiscoveryBuiltinWorkflow {
                fetcher: &self.fetcher,
                exa: fixed_exa
                    .as_ref()
                    .map(|exa| exa as &dyn super::discovery::ExaCapability),
                permitted: &self.discovery_providers,
                timeout_ceiling: self.web_timeout_ceiling,
                fallback: self.fallback.as_ref(),
            };
            let web = PublicWebBuiltinWorkflow {
                fetcher: &self.fetcher,
                browser: &self.browser,
                fallback: &discovery,
                clock: self.clock.as_ref(),
                timeout_ceiling: self.web_timeout_ceiling,
            };
            let data = DataBuiltinWorkflow {
                provider: self.data_config.as_ref(),
                fallback: &web,
            };
            data.execute_for_workflow(id, request, authored, workflow_id)
                .await
        })
    }
}

impl<F: GuardedFetch + Sync + Send, B: BrowserBridge + Sync + Send> BuiltinWorkflow
    for OwnedBuiltinHost<F, B>
{
    fn execute<'a>(
        &'a self,
        _id: &'a str,
        _request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if workflow_id != &self.workflow_id {
                return Err(AdapterError("invalid or unauthorized workflow".into()));
            }
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            let unavailable = Unavailable;
            let intent = WriteIntentBuiltinWorkflow {
                root: self.intent_root.clone(),
                owner_root: self.owner_root.clone(),
                store_id: self.intent_store_id.clone(),
                scope: self.intent_scope.clone(),
                workflow_id: self.workflow_id.clone(),
                fallback: &unavailable,
            };
            let memory = MemoryBuiltinWorkflow {
                store: OwnerMemoryStore::new(&self.owner_root, self.clock.as_ref()),
                workflow_id: self.workflow_id.clone(),
                allowed_memories: self.allowed_memories.clone(),
                query_limits: self.memory_query_limits,
                default_node_id: self.default_node_id.clone(),
                fallback: &intent,
            };
            let persona = PersonaMemoryBuiltin {
                store: OwnerMemoryStore::new(&self.owner_root, self.clock.as_ref()),
                workflow_id: &self.workflow_id,
                allowed_memories: &self.allowed_memories,
                grant: self.persona_memory.as_ref(),
                fallback: &memory,
            };
            let cache = CacheBuiltinWorkflow {
                store: OwnerCacheStore::new(&self.owner_root),
                workflow_id: self.workflow_id.clone(),
                allowed_scopes: self.cache_scopes.clone(),
                maintenance_cache_ids: self.maintenance_cache_ids.clone(),
                clock: self.clock.as_ref(),
                fallback: &persona,
            };
            let kv = LazyKv {
                root: &self.owner_root,
                store_id: &self.kv_store_id,
                workflow_id: &self.workflow_id,
                scopes: &self.kv_scopes,
                fallback: &cache,
            };
            let fixed_exa = self
                .discovery_credentials
                .as_deref()
                .map(|credentials| FixedExa {
                    credentials: credentials as &dyn DiscoveryCredentials,
                });
            let discovery = DiscoveryBuiltinWorkflow {
                fetcher: &self.fetcher,
                exa: fixed_exa
                    .as_ref()
                    .map(|exa| exa as &dyn super::discovery::ExaCapability),
                permitted: &self.discovery_providers,
                timeout_ceiling: self.web_timeout_ceiling,
                fallback: &kv,
            };
            let web = PublicWebBuiltinWorkflow {
                fetcher: &self.fetcher,
                browser: &self.browser,
                fallback: &discovery,
                clock: self.clock.as_ref(),
                timeout_ceiling: self.web_timeout_ceiling,
            };
            let data = DataBuiltinWorkflow {
                provider: self.data_config.as_ref(),
                fallback: &web,
            };
            data.execute_for_workflow(id, request, authored, workflow_id)
                .await
        })
    }
}

struct LazyKv<'a> {
    root: &'a OwnerRoot,
    store_id: &'a str,
    workflow_id: &'a WorkflowId,
    scopes: &'a BTreeSet<String>,
    fallback: &'a dyn BuiltinWorkflow,
}
impl BuiltinWorkflow for LazyKv<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_for_workflow(
            id,
            request,
            PluginAuthoredContext::default(),
            self.workflow_id,
        )
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if !matches!(
                id,
                "noko/kv-set"
                    | "noko/kv-get"
                    | "noko/kv-delete"
                    | "noko/kv-list"
                    | "noko/collection-checkpoint"
                    | "noko/page-state"
            ) {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            }
            let kv = KvBuiltinWorkflow {
                store: OwnerKvStore::new(self.root, self.store_id)
                    .map_err(|_| AdapterError("invalid host KV store".into()))?,
                workflow_id: self.workflow_id.clone(),
                allowed_scopes: self.scopes.clone(),
                fallback: self.fallback,
            };
            kv.execute_for_workflow(id, request, authored, workflow_id)
                .await
        })
    }
}

struct Unavailable;
impl BuiltinWorkflow for Unavailable {
    fn execute<'a>(
        &'a self,
        _id: &'a str,
        _request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("built-in action unavailable".into())) })
    }
}

impl<F: GuardedFetch + Sync, B: BrowserBridge + Sync> BuiltinWorkflow for BuiltinHost<'_, F, B> {
    fn execute<'a>(
        &'a self,
        _id: &'a str,
        _request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
    }

    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if workflow_id != &self.workflow_id {
                return Err(AdapterError("invalid or unauthorized workflow".into()));
            }
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            let unavailable = Unavailable;
            let intent = WriteIntentBuiltinWorkflow {
                root: self.intent_root.clone(),
                owner_root: self.owner_root.clone(),
                store_id: self.intent_store_id.clone(),
                scope: self.intent_scope.clone(),
                workflow_id: self.workflow_id.clone(),
                fallback: &unavailable,
            };
            let memory = MemoryBuiltinWorkflow {
                store: OwnerMemoryStore::new(&self.owner_root, self.clock),
                workflow_id: self.workflow_id.clone(),
                allowed_memories: self.allowed_memories.clone(),
                query_limits: self.memory_query_limits,
                default_node_id: self.default_node_id.clone(),
                fallback: &intent,
            };
            let persona = PersonaMemoryBuiltin {
                store: OwnerMemoryStore::new(&self.owner_root, self.clock),
                workflow_id: &self.workflow_id,
                allowed_memories: &self.allowed_memories,
                grant: self.persona_memory.as_ref(),
                fallback: &memory,
            };
            let routine = if self.routines_enabled && super::routine::is_routine(id) {
                Some(RoutineBuiltinWorkflow::new(
                    &self.owner_root,
                    self.workflow_id.clone(),
                    self.activator.clone(),
                    self.bot_exists.clone(),
                    &persona,
                )?)
            } else {
                None
            };
            let cache = CacheBuiltinWorkflow {
                store: OwnerCacheStore::new(&self.owner_root),
                workflow_id: self.workflow_id.clone(),
                allowed_scopes: self.cache_scopes.clone(),
                maintenance_cache_ids: self.maintenance_cache_ids.clone(),
                clock: self.clock,
                fallback: routine
                    .as_ref()
                    .map_or(&persona as &dyn BuiltinWorkflow, |r| r),
            };
            let kv = LazyKv {
                root: &self.owner_root,
                store_id: &self.kv_store_id,
                workflow_id: &self.workflow_id,
                scopes: &self.kv_scopes,
                fallback: &cache,
            };
            let fixed_exa = self
                .discovery_credentials
                .map(|credentials| FixedExa { credentials });
            let discovery = DiscoveryBuiltinWorkflow {
                fetcher: self.fetcher,
                exa: fixed_exa
                    .as_ref()
                    .map(|exa| exa as &dyn super::discovery::ExaCapability),
                permitted: self.discovery_providers,
                timeout_ceiling: self.web_timeout_ceiling,
                fallback: &kv,
            };
            let web = PublicWebBuiltinWorkflow {
                fetcher: self.fetcher,
                browser: self.browser,
                fallback: &discovery,
                clock: self.clock,
                timeout_ceiling: self.web_timeout_ceiling,
            };
            let data = DataBuiltinWorkflow {
                provider: self.data_config,
                fallback: &web,
            };
            data.execute_for_workflow(id, request, authored, workflow_id)
                .await
        })
    }
}

#[cfg(test)]
mod owner_layout_tests {
    use super::*;
    #[test]
    fn owner_root_layout_unchanged() {
        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap();
        let owner = AuthenticatedOwner::for_test("test-owner");
        let actual = OwnerRoot::new(&root_path, &owner).unwrap();
        assert_eq!(actual.as_path(), root_path.join(".noko/host-state/owners/6ac7d958de501c93a3300a8551c85a0fadf2637b60d8d7da425459137862fdcb"));
    }
}
