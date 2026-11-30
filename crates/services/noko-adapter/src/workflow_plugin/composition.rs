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
use noko_store_sqlite::SqliteStore;
use noko_workflow::model::WorkflowId;

use super::{
    BuiltinWorkflow,
    cache::CacheBuiltinWorkflow,
    data::{DataBuiltinWorkflow, DataConfigProvider},
    discovery::{DiscoveryBuiltinWorkflow, DiscoveryCredentials, FixedExa},
    kv::KvBuiltinWorkflow,
    memory::MemoryBuiltinWorkflow,
    public_web::PublicWebBuiltinWorkflow,
    routine::{BotLookup, RoutineBuiltinWorkflow},
};
use crate::write_intent::WriteIntentBuiltinWorkflow;

/// All authority and provider dependencies are supplied by the host, never by node input.
pub struct BuiltinHost<'a, F, B> {
    pub workflow_id: WorkflowId,
    pub data_config: &'a dyn DataConfigProvider,
    pub kv_root: PathBuf,
    pub kv_store_id: String,
    pub kv_scopes: BTreeSet<String>,
    pub cache_store: CacheStore,
    pub cache_scopes: BTreeSet<String>,
    pub maintenance_cache_ids: BTreeSet<String>,
    pub memory_root: PathBuf,
    pub allowed_memories: BTreeSet<String>,
    pub memory_query_limits: RecordQueryLimits,
    pub default_node_id: Option<String>,
    pub routine_store: Arc<SqliteStore>,
    pub routine_event_root: PathBuf,
    pub routine_store_root: String,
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
                store_id: self.intent_store_id.clone(),
                scope: self.intent_scope.clone(),
                workflow_id: self.workflow_id.clone(),
                fallback: &unavailable,
            };
            let memory = MemoryBuiltinWorkflow {
                store: MemoryStore::new(&self.memory_root, self.clock),
                workflow_id: self.workflow_id.clone(),
                allowed_memories: self.allowed_memories.clone(),
                query_limits: self.memory_query_limits,
                default_node_id: self.default_node_id.clone(),
                fallback: &intent,
            };
            let routine = RoutineBuiltinWorkflow {
                store: self.routine_store.clone(),
                workflow_id: self.workflow_id.clone(),
                event_root: self.routine_event_root.clone(),
                store_root: self.routine_store_root.clone(),
                activator: self.activator.clone(),
                bot_exists: self.bot_exists.clone(),
                fallback: &memory,
            };
            let cache = CacheBuiltinWorkflow {
                store: self.cache_store.clone(),
                workflow_id: self.workflow_id.clone(),
                allowed_scopes: self.cache_scopes.clone(),
                maintenance_cache_ids: self.maintenance_cache_ids.clone(),
                clock: self.clock,
                fallback: &routine,
            };
            let kv = KvBuiltinWorkflow {
                store: KvStore::new(&self.kv_root, &self.kv_store_id)
                    .map_err(|_| AdapterError("invalid host KV store".into()))?,
                workflow_id: self.workflow_id.clone(),
                allowed_scopes: self.kv_scopes.clone(),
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
