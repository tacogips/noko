//! Composition of trusted workflow handlers.
use super::*;
use noko_adapter::workflow_plugin::composition::OwnerRoot;

impl<F, B> ServerBuiltinHost<F, B>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    pub(super) fn bind_persona(
        &self,
        workflow: &ValidatedWorkflow,
        owner: Option<&noko_adapter::workflow_plugin::AuthenticatedOwner>,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        let p = &self.ports;
        let id = workflow.definition.authored().id.clone();
        let mut grants = p
            .grants
            .iter()
            .filter(|((_, workflow_id), _)| workflow_id == &id);
        let ((origin, _), grants_for_origin) = grants.next().ok_or_else(invalid)?;
        if grants.next().is_some() {
            return Err(invalid());
        }
        let grants = grants_for_origin;
        let persona_memory = persona::authorize(
            grants.persona_memory.as_ref(),
            owner.map(|owner| owner.as_str()),
            origin,
            self.catalog_origins
                .as_ref()
                .and_then(|origins| origins.get(&id)),
            &grants.memories,
        )?;
        let owner_root = owner
            .map(|owner| OwnerRoot::new(&p.root, owner))
            .transpose()
            .map_err(|_| invalid())?;
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            if let Some(root) = &owner_root {
                Arc::new(OwnedBuiltinHost {
                    workflow_id: id.clone(),
                    data_config: p.data_config.clone(),
                    owner_root: root.clone(),
                    kv_store_id: "state".into(),
                    kv_scopes: grants.kv_scopes.clone(),
                    cache_scopes: grants.cache_scopes.clone(),
                    maintenance_cache_ids: grants.maintenance_cache_ids.clone(),
                    allowed_memories: grants.memories.clone(),
                    persona_memory,
                    memory_query_limits: RecordQueryLimits::default(),
                    default_node_id: None,
                    intent_root: p.root.clone(),
                    intent_store_id: "intent".into(),
                    intent_scope: "workflow".into(),
                    clock: p.clock.clone(),
                    fetcher: p.fetcher.clone(),
                    browser: p.browser.clone(),
                    discovery_providers: p.discovery_providers.clone(),
                    discovery_credentials: p.discovery_credentials.clone(),
                    web_timeout_ceiling: p.web_timeout_ceiling,
                })
            } else {
                Arc::new(
                    noko_adapter::workflow_plugin::composition::OwnedStatelessBuiltinHost {
                        workflow_id: id.clone(),
                        data_config: p.data_config.clone(),
                        clock: p.clock.clone(),
                        fetcher: p.fetcher.clone(),
                        browser: p.browser.clone(),
                        discovery_providers: p.discovery_providers.clone(),
                        discovery_credentials: p.discovery_credentials.clone(),
                        web_timeout_ceiling: p.web_timeout_ceiling,
                        fallback: Arc::new(OwnerRequired),
                    },
                )
            };
        let web_collect = workflow.steps.iter().any(|step| {
            matches!(
                &step.plugin_target,
                Some(noko_workflow::plugin::AuthorizedPluginTarget::ManifestAction {
                    package_id,
                    action_name,
                    ..
                }) if package_id == "web" && action_name == "collect"
            )
        });
        if (grants.command.is_some()
            || grants.speech.is_some()
            || grants.media.is_some()
            || grants.home_assistant.is_some()
            || grants.typesafe.is_some()
            || grants.openrouter_decisions.is_some()
            || !grants.sdk_workers.is_empty()
            || web_collect)
            && self
                .catalog_origins
                .as_ref()
                .and_then(|origins| origins.get(&id))
                != Some(origin)
        {
            return Err(invalid());
        }
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            Arc::new(RoutineHost {
                workflow_id: id.clone(),
                owner_root,
                activator: {
                    let registry = grants.routine_deactivation.clone();
                    let pin = if registry.is_some() {
                        let pin = workflow.definition.source_pin().ok_or_else(invalid)?;
                        if owner.is_none()
                            || pin.origin_id != *origin
                            || self
                                .catalog_origins
                                .as_ref()
                                .and_then(|origins| origins.get(&id))
                                != Some(origin)
                        {
                            return Err(invalid());
                        }
                        Some(pin.clone())
                    } else {
                        None
                    };
                    Some(Arc::new(BoundRoutineActivator {
                        registry,
                        workflow_id: id.clone(),
                        pin,
                    })
                        as Arc<dyn noko_registry::routine::Activator + Send + Sync>)
                },
                fallback: builtins,
            });
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            match (&grants.command, &p.command) {
                (Some(grant), Some(command)) => Arc::new(CommandResultHost {
                    workflow_id: id.clone(),
                    executables: grant.executables.clone(),
                    working_roots: grant.working_roots.clone(),
                    base_directory: grant.base_directory.clone(),
                    env_allowlist: grant.env_allowlist.clone(),
                    allow_templated_arguments: grant.allow_templated_arguments,
                    timeout_ceiling: grant.timeout_ceiling.min(p.timeout),
                    runner: command.runner.clone(),
                    pool: command.pool.clone(),
                    weight: grant.weight,
                    lifecycle: command.lifecycle.clone(),
                    fallback: builtins.clone(),
                }),
                (Some(_), None) => return Err(invalid()),
                (None, _) => builtins,
            };
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            if let Some(grant) = &grants.speech {
                Arc::new(speech::SpeechHost {
                    workflow_id: id.clone(),
                    grant: speech::bounded_grant(grant, p.timeout),
                    media: grants
                        .media
                        .as_ref()
                        .map(|media| -> Result<_, ExecutionRejection> {
                            Ok(media_projection::MediaArtifactProjector {
                                root: media.output_root.clone(),
                                max_input_bytes: media.max_input_bytes,
                                pinned_root: Arc::new(
                                    noko_fsafe::Root::open(&media.output_root, true, None)
                                        .map_err(|_| invalid())?,
                                ),
                                references: media
                                    .artifacts
                                    .values()
                                    .flatten()
                                    .map(serde_json::to_value)
                                    .collect::<Result<Vec<_>, _>>()
                                    .map_err(|_| invalid())?,
                            })
                        })
                        .transpose()?,
                    clock: p.clock.clone(),
                    fallback: builtins,
                })
            } else {
                builtins
            };
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> = if let Some(grant) =
            &grants.media
        {
            if grant.validate_credentials().is_err() {
                return Err(ExecutionRejection {
                    code: "MEDIA_CREDENTIAL_INVALID".into(),
                    message: "Media provider credential is invalid".into(),
                });
            }
            if !grant.valid() || p.timeout.is_zero() {
                return Err(invalid());
            }
            let mut grant = grant.clone();
            grant.timeout = grant.timeout.min(p.timeout);
            let authority_path = p.root.join("media-authority");
            if authority_path.starts_with(&grant.output_root)
                || grant.output_root.starts_with(&authority_path)
            {
                return Err(invalid());
            }
            let host_root = noko_fsafe::Root::open(&p.root, true, None).map_err(|_| invalid())?;
            let _ = host_root.mkdir_at("media-authority", 0o700);
            crate::configuration::ConfigurationStore::open(&authority_path)
                .map_err(|_| invalid())?;
            let providers: Vec<_> = grant.providers.iter().map(|(provider, provider_grant)| serde_json::json!({
                    "provider": format!("{provider:?}"), "endpoint": provider_grant.base_url,
                    "credentialHash": provider_grant.credential.as_ref().map(|value| media::grant_credential_fingerprint(value)),
                    "defaultModel": provider_grant.default_model, "models": provider_grant.models,
                })).collect();
            #[cfg(not(target_os = "macos"))]
            if grant.apple.is_some() {
                return Err(invalid());
            }
            let apple_pin = grant
                .apple
                .as_ref()
                .map(|_| media::local::apple::AppleSay::admit())
                .transpose()
                .map_err(|_| invalid())?;
            let command_pin = grant
                .command
                .as_ref()
                .map(|g| media::local::pin_program(&g.program))
                .transpose()
                .map_err(|_| invalid())?;
            #[cfg(unix)]
            let tool_pins = grant
                .tools
                .as_ref()
                .map(media::tools::ToolProfile::new)
                .transpose()
                .map_err(|_| invalid())?;
            #[cfg(unix)]
            let tool_identity = tool_pins.as_ref().map(media::tools::ToolProfile::identity);
            #[cfg(not(unix))]
            let tool_identity: Option<String> = None;
            let grant_identity = serde_json::json!({"origin": origin, "workflow": id.as_str(),
                    "outputRoot": grant.output_root, "providers": providers, "tools": tool_identity,
                    "apple": apple_pin.as_ref().map(|p| format!("{:?}", p.identity)), "command": grant.command.as_ref().map(|c| serde_json::json!({"program":c.program,"identity":command_pin.as_ref().map(|p| format!("{:?}", p.1)),"arguments":c.arguments,"format":c.format})),
                    "defaultProvider": format!("{:?}", grant.default_provider),
                    "timeoutNanos": grant.timeout.as_nanos().to_string(), "maxInputBytes": grant.max_input_bytes});
            let scope = format!(
                "media:{}",
                media::grant_credential_fingerprint(&format!("{origin}\0{}", id.as_str()))
            );
            #[cfg(unix)]
            let container_lifecycle = Arc::new(media::container::ContainerLifecycle::default());
            Arc::new(media::MediaHost {
                workflow_id: id.clone(),
                pinned_root: Arc::new(
                    noko_fsafe::Root::open(&grant.output_root, true, None)
                        .map_err(|_| invalid())?,
                ),
                cache: Arc::new(media::Cache::new(&authority_path, scope).map_err(|_| invalid())?),
                grant_identity,
                #[cfg(unix)]
                tools: tool_pins,
                #[cfg(unix)]
                container_lifecycle: container_lifecycle.clone(),
                #[cfg(unix)]
                container_runner: grant.tools.as_ref().and_then(|tools| {
                    p.command.as_ref().map(|ports| {
                        #[cfg(test)]
                        let inner: Arc<
                            dyn media::container::MediaContainerRunner,
                        > = ports.media_runner.clone().unwrap_or_else(|| {
                            Arc::new(media::container::OciMediaRunner::new(
                                tools,
                                ports.runner.clone(),
                            ))
                        });
                        #[cfg(not(test))]
                        let inner: Arc<
                            dyn media::container::MediaContainerRunner,
                        > = Arc::new(media::container::OciMediaRunner::new(
                            tools,
                            ports.runner.clone(),
                        ));
                        Arc::new(media::container::AdmittedMediaRunner {
                            inner,
                            pool: ports.pool.clone(),
                            lifecycle: container_lifecycle.clone(),
                        })
                            as Arc<dyn media::container::MediaContainerRunner>
                    })
                }),
                local: match (&grant.apple, &grant.command, &p.command) {
                    (None, None, _) if grant.tools.is_none() => None,
                    (_, _, Some(c)) => Some(media::local::Ports {
                        runner: c.runner.clone(),
                        pool: c.pool.clone(),
                        lifecycle: c.lifecycle.clone(),
                        #[cfg(target_os = "macos")]
                        apple: apple_pin,
                        command_executable: command_pin.map(|p| p.0),
                    }),
                    _ => return Err(invalid()),
                },
                grant,
                clock: p.clock.clone(),
                fallback: builtins,
            })
        } else {
            builtins
        };
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            if let Some(grant) = &grants.home_assistant {
                if !grant.valid() || p.timeout.is_zero() {
                    return Err(invalid());
                }
                let mut grant = grant.clone();
                grant.timeout = grant.timeout.min(p.timeout);
                Arc::new(home_assistant::HomeAssistantHost {
                    workflow_id: id.clone(),
                    grant,
                    fallback: builtins,
                })
            } else {
                builtins
            };
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            Arc::new(decision_host::DecisionHost {
                workflow_id: id.clone(),
                typesafe: grants.typesafe.clone().map(|mut grant| {
                    grant.timeout = grant.timeout.min(p.timeout);
                    grant
                }),
                openrouter: grants.openrouter_decisions.clone().map(|mut grant| {
                    grant.timeout = grant.timeout.min(p.timeout);
                    grant
                }),
                clock: p.clock.clone(),
                transport: p.sdk_transport.clone(),
                fallback: builtins,
            });
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> =
            Arc::new(sdk_worker::SdkWorkerHost {
                workflow_id: id.clone(),
                grants: grants.sdk_workers.clone(),
                transport: p.sdk_transport.clone(),
                clock: p.clock.clone(),
                timeout: p.timeout,
                allow_loopback_http: p.sdk_allow_loopback_http,
                fallback: builtins,
            });
        let builtins: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow> = Arc::new(
            noko_adapter::workflow_plugin::data::gather::OwnedGatherHost {
                workflow_id: id.clone(),
                store: p.store.clone(),
                fallback: builtins,
            },
        );
        let builtins = Arc::new(crate::workflow_ops::WorkflowOpsExecutor {
            fallback: builtins,
            grant: grants.workflow_ops.clone().map(|mut grant| {
                if self
                    .catalog_origins
                    .as_ref()
                    .and_then(|origins| origins.get(&id))
                    .map(String::as_str)
                    != Some(origin)
                {
                    grant.private = None;
                }
                grant
            }),
            ceiling: grants.caller_ceiling.clone(),
            owner: owner.map(|owner| owner.as_str().to_owned()),
            origin: self
                .catalog_origins
                .as_ref()
                .and_then(|origins| origins.get(&id))
                .cloned(),
            catalog: self.workflow_catalog.clone(),
            store: Some(p.store.clone()),
            apply_port: crate::workflow_ops::apply_port(crate::workflow_ops::ApplyPortContext {
                resources: grants.workflow_apply.as_ref().filter(|resources| {
                    self.apply_preflight
                        .as_ref()
                        .and_then(|(policy, names)| {
                            names
                                .get(&id)
                                .and_then(|name| policy.resolve(name, None).ok())
                        })
                        .is_some_and(|trusted| {
                            trusted.catalog.allowed == resources.plugins.allowed
                                && trusted.actions == resources.actions
                        })
                }),
                grant: grants.workflow_ops.as_ref(),
                ceiling: &grants.caller_ceiling,
                owner: owner.map(|owner| owner.as_str()),
                origin,
                catalog_origin: self
                    .catalog_origins
                    .as_ref()
                    .and_then(|origins| origins.get(&id)),
                workflow: &id,
                catalog: self.workflow_catalog.as_ref(),
            }),
            create_port: crate::workflow_ops::create_port(
                crate::workflow_ops::CreatePortContext {
                    grant: grants.workflow_ops.as_ref(),
                    ceiling: &grants.caller_ceiling,
                    owner: owner.map(|owner| owner.as_str()),
                    origin,
                    catalog_origin: self
                        .catalog_origins
                        .as_ref()
                        .and_then(|origins| origins.get(&id)),
                    workflow: &id,
                    catalog: self.workflow_catalog.as_ref(),
                    store: p.store.clone(),
                    clock: p.clock.clone(),
                },
            )?,
        });
        let builtins = local_git::bind_cancellation(
            grants.local_git.as_ref(),
            &id,
            grants.git_commit.is_none(),
            grants.git_transport.is_none(),
            builtins,
        );
        Ok(OwnedWorkflowPluginAdapter {
            workflow_id: id.clone(),
            stores: p.stores.clone(),
            admission: (p.admission)()?,
            registry: p.registry.clone(),
            host: (p.launch)(),
            bindings: (p.bindings)(),
            commands: Arc::new(noko_adapter::gmail_workflow::GmailReadRouter(Arc::new(
                noko_adapter::instagram_workflow::InstagramReadRouter(Arc::new(
                    noko_adapter::web_workflow::WebCollectRouter(p.commands.clone()),
                )),
            ))),
            builtins,
            git_commit: git_commit::bind(
                grants.git_commit.as_ref(),
                owner.map(|owner| owner.as_str()),
                origin,
                self.catalog_origins
                    .as_ref()
                    .and_then(|origins| origins.get(&id)),
                workflow,
                self.workflow_catalog.as_ref(),
                &p.store,
            )
            .or_else(|| {
                local_git::bind_commit(
                    grants.local_git.as_ref(),
                    owner.map(|owner| owner.as_str()),
                    origin,
                    workflow,
                    &p.store,
                )
            }),
            git_transport: git_commit::bind_transport(
                grants.git_transport.as_ref(),
                owner.map(|owner| owner.as_str()),
                origin,
                self.catalog_origins
                    .as_ref()
                    .and_then(|origins| origins.get(&id)),
                workflow,
                self.workflow_catalog.as_ref(),
                &p.store,
            )
            .or_else(|| {
                local_git::bind_push(
                    grants.local_git.as_ref(),
                    owner.map(|owner| owner.as_str()),
                    workflow,
                    &p.store,
                )
            }),
            caller_ceiling: grants.caller_ceiling.clone(),
            timeout: p.timeout,
        })
    }
}

struct OwnerRequired;
impl noko_adapter::workflow_plugin::BuiltinWorkflow for OwnerRequired {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async {
            Err(noko_session::AdapterError(
                "authenticated owner required".into(),
            ))
        })
    }
}

/// Authority available to a host-scoped routine activator.
#[derive(Clone, Copy)]
pub enum HostRoutineAuthority {
    /// The in-process CLI operates as the trusted local owner.
    TrustedLocal,
    /// Deactivation requires an authenticated request matching the durable owner.
    /// Legacy ownerless routines cannot complete with deactivation requested;
    /// an administrator must recreate them or migrate their owner metadata.
    AuthenticatedOwner,
    /// Request principal and owner are unavailable; deny deactivation.
    Deny,
}

/// Construct a host-scoped routine activator backed by the configured user catalog.
/// The selected source is pinned and revision checked before deactivation.
pub fn host_routine_activator(
    registry: Arc<noko_registry::service::RegistryService>,
    catalog: Arc<noko_registry::catalog::Catalog>,
    authority: HostRoutineAuthority,
) -> Arc<dyn noko_registry::routine::Activator + Send + Sync> {
    Arc::new(HostRoutineActivator {
        registry,
        catalog,
        authority,
    })
}

struct HostRoutineActivator {
    authority: HostRoutineAuthority,
    registry: Arc<noko_registry::service::RegistryService>,
    catalog: Arc<noko_registry::catalog::Catalog>,
}

impl HostRoutineActivator {
    fn bound(&self, workflow: &str) -> Result<BoundRoutineActivator, String> {
        let query = noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::User,
            name: workflow.to_owned(),
            origin_id: None,
            include_deactivated: false,
        };
        let (entry, bundle) = self
            .catalog
            .load_resolved(&query)
            .map_err(|e| e.to_string())?;
        if entry.workflow_id != workflow || !entry.mutable {
            return Err("workflow is not a mutable user workflow".into());
        }
        let workflow_id = WorkflowId::new(workflow).map_err(|e| e.to_string())?;
        let pin = bundle.source_pin.ok_or("missing source pin")?;
        Ok(BoundRoutineActivator {
            registry: Some(self.registry.clone()),
            workflow_id,
            pin: Some(pin),
        })
    }
}

impl noko_registry::routine::Activator for HostRoutineActivator {
    fn authorize_owned_deactivation(
        &self,
        workflow: &str,
        principal: &str,
        owner: Option<&str>,
    ) -> Result<(), String> {
        if !matches!(self.authority, HostRoutineAuthority::AuthenticatedOwner)
            || principal.trim().is_empty()
            || owner != Some(principal)
        {
            return Err("routine deactivation requires owner authority".into());
        }
        self.bound(workflow)?.authorize_deactivation(workflow)
    }
    fn deactivate_owned(
        &self,
        workflow: &str,
        principal: &str,
        owner: Option<&str>,
    ) -> Result<(), String> {
        self.authorize_owned_deactivation(workflow, principal, owner)?;
        self.bound(workflow)?.deactivate(workflow)
    }
    fn validate_deactivation_target(&self, workflow: &str) -> Result<(), String> {
        self.bound(workflow)?.validate_deactivation_target(workflow)
    }
    fn authorize_deactivation(&self, workflow: &str) -> Result<(), String> {
        match self.authority {
            HostRoutineAuthority::TrustedLocal => {
                self.bound(workflow)?.authorize_deactivation(workflow)
            }
            HostRoutineAuthority::Deny | HostRoutineAuthority::AuthenticatedOwner => {
                Err("routine deactivation requires owner authority".into())
            }
        }
    }
    fn deactivate(&self, workflow: &str) -> Result<(), String> {
        match self.authority {
            HostRoutineAuthority::TrustedLocal => self.bound(workflow)?.deactivate(workflow),
            HostRoutineAuthority::Deny | HostRoutineAuthority::AuthenticatedOwner => {
                Err("routine deactivation requires owner authority".into())
            }
        }
    }
}

struct BoundRoutineActivator {
    registry: Option<Arc<noko_registry::service::RegistryService>>,
    workflow_id: WorkflowId,
    pin: Option<noko_workflow::model::WorkflowSourcePin>,
}
impl noko_registry::routine::Activator for BoundRoutineActivator {
    fn validate_deactivation_target(&self, workflow: &str) -> Result<(), String> {
        if workflow != self.workflow_id.as_str() {
            return Err("workflow is outside the grant".into());
        }
        Ok(())
    }
    fn authorize_deactivation(&self, workflow: &str) -> Result<(), String> {
        self.validate_deactivation_target(workflow)?;
        self.registry
            .as_ref()
            .ok_or("deactivation is not granted")?;
        Ok(())
    }
    fn deactivate(&self, workflow: &str) -> Result<(), String> {
        self.authorize_deactivation(workflow)?;
        let registry = self
            .registry
            .as_ref()
            .ok_or("deactivation is not granted")?;
        let pin = self.pin.as_ref().ok_or("missing source pin")?;
        let query = noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::User,
            name: workflow.to_owned(),
            origin_id: Some(pin.origin_id.clone()),
            include_deactivated: false,
        };
        let entry = registry.resolve(&query).map_err(|e| e.to_string())?;
        if entry.workflow_id != workflow {
            return Err("workflow identity mismatch".into());
        }
        registry
            .set_activation_for_origin(
                &query,
                &pin.definition_revision,
                true,
                Some(noko_registry::activation::ActivationRecord {
                    reason: "routine completed".into(),
                }),
            )
            .map_err(|e| e.to_string())?;
        Ok(())
    }
}

struct RoutineHost {
    workflow_id: WorkflowId,
    owner_root: Option<OwnerRoot>,
    activator: Option<Arc<dyn noko_registry::routine::Activator + Send + Sync>>,
    fallback: Arc<dyn noko_adapter::workflow_plugin::BuiltinWorkflow>,
}
impl noko_adapter::workflow_plugin::BuiltinWorkflow for RoutineHost {
    fn supports_step_timeout(
        &self,
        id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.supports_step_timeout(id, target)
    }
    fn step_teardown_verified(
        &self,
        id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.step_teardown_verified(id, target)
    }
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async {
            Err(noko_session::AdapterError(
                "validated workflow identity required".into(),
            ))
        })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
        authored: noko_session::PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async move {
            if !matches!(
                id,
                "noko/routine-create"
                    | "noko/routine-list"
                    | "noko/routine-get"
                    | "noko/routine-update-status"
                    | "noko/routine-complete"
                    | "noko/routine-delete"
            ) {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            }
            let reject =
                || noko_session::AdapterError("invalid or unauthorized routine request".into());
            let owner_root = self
                .owner_root
                .as_ref()
                .ok_or_else(|| noko_session::AdapterError("authenticated owner required".into()))?;
            if workflow_id != &self.workflow_id || request.cancel.is_cancelled() {
                return Err(reject());
            }
            let host = noko_adapter::workflow_plugin::routine::RoutineBuiltinWorkflow::new(
                owner_root,
                self.workflow_id.clone(),
                self.activator.clone(),
                None,
                self.fallback.as_ref(),
            )?;
            host.execute_for_workflow(id, request, authored, workflow_id)
                .await
        })
    }
}

#[cfg(test)]
mod routine_activation_tests {
    use super::*;
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
        routine::Activator,
        service::RegistryService,
    };
    use std::os::unix::fs::PermissionsExt;

    #[tokio::test]
    async fn ownerless_host_refuses_storage_actions() {
        use noko_adapter::workflow_plugin::BuiltinWorkflow;
        let workflow_id = WorkflowId::new("flow").unwrap();
        let host = RoutineHost {
            workflow_id: workflow_id.clone(),
            owner_root: None,
            activator: None,
            fallback: Arc::new(OwnerRequired),
        };
        let request = noko_session::PluginExecutionRequest {
            operation_id: "test".into(),
            input: serde_json::json!({}),
            attachments: vec![],
            cancel: tokio_util::sync::CancellationToken::new(),
        };
        for id in [
            "noko/kv-get",
            "noko/cache-get",
            "noko/memory-load",
            "noko/routine-list",
            "noko/write-intent-store",
        ] {
            let error = host
                .execute_for_workflow(id, &request, Default::default(), &workflow_id)
                .await
                .unwrap_err();
            assert!(
                error.to_string().contains("authenticated owner required"),
                "{id}: {error}"
            );
        }
    }

    #[test]
    fn granted_activator_deactivates_only_bound_workflow_durably() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let registry_path = root.join("temporary-workflows");
        for path in [
            root.join("project"),
            registry_path.join(".registry-state"),
            registry_path.join(".registry-state/locks"),
            registry_path.join(".registry-state/transactions"),
            registry_path.join("flow"),
        ] {
            std::fs::create_dir_all(&path).unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::write(
            registry_path.join("flow/workflow.json"),
            br#"{"id":"flow","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        let registry = MutableRegistry::new(registry_path, root.clone());
        let catalog = Arc::new(Catalog::new(
            root.join("project"),
            root.clone(),
            registry.clone(),
        ));
        let query = WorkflowQuery {
            scope: WorkflowScope::User,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        };
        let entry = catalog.resolve(&query).unwrap();
        let revision = registry
            .open("flow", &|_| true)
            .unwrap()
            .definition_revision;
        let service = Arc::new(RegistryService::with_shared_catalog(
            registry,
            catalog.clone(),
        ));
        let host = HostRoutineActivator {
            authority: HostRoutineAuthority::Deny,
            registry: service.clone(),
            catalog: catalog.clone(),
        };
        assert!(host.validate_deactivation_target("flow").is_ok());
        assert!(host.authorize_deactivation("flow").is_err());
        assert!(host.deactivate("flow").is_err());
        assert!(catalog.resolve(&query).is_ok());
        let authenticated = HostRoutineActivator {
            authority: HostRoutineAuthority::AuthenticatedOwner,
            registry: service.clone(),
            catalog: catalog.clone(),
        };
        assert!(
            authenticated
                .authorize_owned_deactivation("flow", "alice", Some("alice"))
                .is_ok()
        );
        assert!(
            authenticated
                .authorize_owned_deactivation("flow", "bob", Some("alice"))
                .is_err()
        );
        assert!(
            authenticated
                .authorize_owned_deactivation("flow", "alice", None)
                .is_err()
        );
        assert!(authenticated.deactivate("flow").is_err());
        let activator = BoundRoutineActivator {
            registry: Some(service),
            workflow_id: WorkflowId::new("flow").unwrap(),
            pin: Some(noko_workflow::model::WorkflowSourcePin {
                origin_id: entry.candidate.origin_id,
                mutable_registry_digest: String::new(),
                definition_revision: revision,
            }),
        };
        assert!(activator.deactivate("other").is_err());
        let trusted = HostRoutineActivator {
            authority: HostRoutineAuthority::TrustedLocal,
            registry: host.registry.clone(),
            catalog: host.catalog.clone(),
        };
        assert!(trusted.authorize_deactivation("flow").is_ok());
        trusted.deactivate("flow").unwrap();
        let reopened_registry =
            MutableRegistry::new(root.join("temporary-workflows"), root.clone());
        let reopened = Catalog::new(root.join("project"), root.clone(), reopened_registry);
        assert!(reopened.resolve(&query).is_err());
        let inactive = WorkflowQuery {
            include_deactivated: true,
            ..query
        };
        assert!(!reopened.resolve(&inactive).unwrap().candidate.active);
    }
}
