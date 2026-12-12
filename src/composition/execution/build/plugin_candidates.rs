use super::*;

pub(super) fn collect_plugin_candidates(
    ctx: &Composition,
    working_dir: &std::path::Path,
    definition: &WorkflowDefinition,
    overrides: &HostOverrides,
    extra_plugins: &[&str],
    actions: &mut Vec<noko_workflow::validate::ResolvedPluginAction>,
) -> Result<(), BuildError> {
    if overrides.serve_plugins.is_some() {
        let stores = host::plugin_stores(ctx, working_dir)?;
        let refs: Vec<_> = stores.iter().map(Arc::as_ref).collect();
        let admission = host::plugin_admission(&ctx.home).map_err(BuildError::Rejected)?;
        let resolver = noko_plugin::resolution::PluginResolver::new(&refs, &admission);
        let mut candidates_by_alias =
            BTreeMap::<String, Vec<(noko_workflow::validate::ResolvedPluginAction, bool)>>::new();
        let mut candidates_by_canonical = candidates_by_alias.clone();
        let mut failed_plugins = BTreeSet::new();
        for store in &stores {
            let snapshot = store.read().map_err(|e| BuildError::Usage(e.to_string()))?;
            for record in snapshot.records().filter(|record| record.enabled()) {
                let admitted = match noko_plugin::lifecycle::PluginLifecycle::new(store, &admission)
                    .admit_enabled(record.id())
                {
                    Ok(admitted) => admitted,
                    Err(error) => {
                        eprintln!("skipping plugin {}: {error}", record.id().as_str());
                        failed_plugins.insert(record.id().as_str().to_owned());
                        continue;
                    }
                };
                for action in admitted.manifest().actions() {
                    if let Some(workflow) = action.workflow_ids.first() {
                        let Some(executable) = admitted.action(&action.name) else {
                            return Err(rejected("Selected plugin could not be admitted"));
                        };
                        let resolved = noko_workflow::validate::ResolvedPluginAction {
                            canonical_id: PluginId::new(workflow)
                                .map_err(|e| BuildError::Usage(e.to_string()))?,
                            package_id: record.id().as_str().to_owned(),
                            action_name: action.name.clone(),
                            version: admitted.manifest().version().to_string(),
                            integrity_digest: admitted.manifest_digest().to_string(),
                            manifest_root: admitted.root_path().to_owned(),
                            entrypoint: executable.path().to_owned(),
                            enabled: true,
                        };
                        let binding_valid = noko_plugin::resolution::require_official_binding(
                            workflow,
                            record.id(),
                            action,
                        )
                        .is_ok();
                        for canonical in &action.workflow_ids {
                            let mut candidate = resolved.clone();
                            candidate.canonical_id = PluginId::new(canonical)
                                .map_err(|e| BuildError::Usage(e.to_string()))?;
                            let valid = noko_plugin::resolution::require_official_binding(
                                canonical,
                                record.id(),
                                action,
                            )
                            .is_ok();
                            candidates_by_canonical
                                .entry(canonical.clone())
                                .or_default()
                                .push((candidate, valid));
                        }
                        for alias in [
                            action.name.clone(),
                            format!("{}/{}", record.id().as_str(), action.name),
                        ] {
                            candidates_by_alias
                                .entry(alias)
                                .or_default()
                                .push((resolved.clone(), binding_valid));
                        }
                    }
                }
            }
            if store.read().map_err(|e| BuildError::Usage(e.to_string()))? != snapshot {
                return Err(rejected("Plugin registry changed during admission"));
            }
        }
        for node in definition
            .authored()
            .nodes
            .iter()
            .chain(&definition.authored().node_registry)
        {
            let plugin = match &node.kind {
                NodeKind::Plugin(plugin) => Some(plugin),
                NodeKind::Registry(registry) => registry.plugin.as_ref(),
                _ => None,
            };
            let Some(plugin) = plugin else { continue };
            let input = plugin.plugin_id.as_str();
            let candidates = if input.starts_with("noko/")
                || input.starts_with("riela/")
                || input.starts_with("vemna/")
                || candidates_by_canonical.contains_key(input)
            {
                &[][..]
            } else {
                candidates_by_alias
                    .get(input)
                    .map(Vec::as_slice)
                    .unwrap_or_default()
            };
            if failed_plugins.iter().any(|id| {
                input
                    .strip_prefix(id)
                    .is_some_and(|suffix| suffix.starts_with('/'))
            }) {
                return Err(rejected("Selected plugin could not be admitted"));
            }
            if candidates.len() > 1 {
                return Err(rejected("Ambiguous plugin action"));
            }
            if let Some((action, binding_valid)) = candidates.first() {
                if !binding_valid {
                    return Err(rejected("Official plugin binding mismatch"));
                }
                if !actions.iter().any(|existing| existing == action) {
                    actions.push(action.clone());
                }
                continue;
            }
            match resolver.resolve(input) {
                Ok(noko_plugin::resolution::ResolvedWorkflowAction::External(action)) => {
                    if actions
                        .iter()
                        .any(|existing| existing.canonical_id.as_str() == action.workflow_id())
                    {
                        continue;
                    }
                    actions.push(noko_workflow::validate::ResolvedPluginAction {
                        canonical_id: PluginId::new(action.workflow_id())
                            .map_err(|e| BuildError::Usage(e.to_string()))?,
                        package_id: action.plugin_id().as_str().to_owned(),
                        action_name: action.action_name().to_owned(),
                        version: action.version(),
                        integrity_digest: action.manifest_digest(),
                        manifest_root: action.plugin_root().to_owned(),
                        entrypoint: action.pinned_executable().to_owned(),
                        enabled: true,
                    });
                }
                Ok(noko_plugin::resolution::ResolvedWorkflowAction::Builtin(_)) => {}
                Err(noko_plugin::resolution::PluginResolutionError::RegistrationUnavailable)
                    if input.starts_with("noko/")
                        && candidates_by_canonical.contains_key(input) =>
                {
                    if noko_plugin::catalog::official_binding(input)
                        .is_some_and(|official| failed_plugins.contains(official.plugin_id))
                    {
                        return Err(rejected("Selected plugin could not be admitted"));
                    }
                    let matches = candidates_by_canonical
                        .get(input)
                        .map(Vec::as_slice)
                        .unwrap_or_default();
                    if matches.len() > 1 {
                        return Err(rejected("Ambiguous plugin action"));
                    }
                    if let Some((action, binding_valid)) = matches.first() {
                        if !binding_valid {
                            return Err(rejected("Official plugin binding mismatch"));
                        }
                        if !actions.iter().any(|existing| existing == action) {
                            actions.push(action.clone());
                        }
                    }
                }
                Err(noko_plugin::resolution::PluginResolutionError::RegistrationUnavailable)
                    if !failed_plugins.is_empty() =>
                {
                    return Err(rejected("Selected plugin could not be admitted"));
                }
                Err(
                    error @ (noko_plugin::resolution::PluginResolutionError::NotFound
                    | noko_plugin::resolution::PluginResolutionError::InvalidIdentifier),
                ) => {
                    eprintln!("plugin resolution failed for {input}: {error:?}");
                    if !extra_plugins.contains(&input) {
                        return Err(BuildError::Rejected(ExecutionRejection {
                            code: "PLUGIN_NOT_FOUND".into(),
                            message: format!("Plugin not found: {input}"),
                        }));
                    }
                }
                Err(error) => return Err(BuildError::Usage(error.to_string())),
            }
        }
    }
    Ok(())
}

/// Compose a synthetic catalog workflow around one standalone action.
#[allow(dead_code)]
pub(crate) async fn build_standalone(
    ctx: &Composition,
    config: LocalExecutionConfig,
    node_ref: &str,
    node_config: serde_json::Value,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    build_standalone_with_overrides(
        ctx,
        config,
        node_ref,
        node_config,
        &HostOverrides::default(),
    )
    .await
}

pub(crate) async fn build_standalone_with_overrides(
    ctx: &Composition,
    mut config: LocalExecutionConfig,
    node_ref: &str,
    node_config: serde_json::Value,
    overrides: &HostOverrides,
) -> Result<(LocalExecution, String, noko_workflow::model::WorkflowId), BuildError> {
    let node_config = overrides.node_config.clone().unwrap_or(node_config);
    let temporary = tempfile::tempdir().map_err(|e| BuildError::Usage(e.to_string()))?;
    let mut actions = Vec::new();
    let node = {
        use noko_plugin::resolution::{PluginResolver, ResolvedWorkflowAction};
        let stores = host::plugin_stores(ctx, &config.working_dir)?;
        let refs: Vec<_> = stores.iter().map(Arc::as_ref).collect();
        let admission = host::plugin_admission(&ctx.home).map_err(BuildError::Rejected)?;
        let selected = PluginResolver::new(&refs, &admission)
            .resolve(node_ref)
            .map_err(|e| BuildError::Usage(e.to_string()))?;
        standalone_policy::check(&selected, overrides).map_err(BuildError::Usage)?;
        let mut canonical = selected.workflow_id().to_owned();
        if let ResolvedWorkflowAction::External(action) = selected {
            canonical = format!("{}/{}", action.plugin_id().as_str(), action.action_name());
            actions.push(noko_workflow::validate::ResolvedPluginAction {
                canonical_id: PluginId::new(action.workflow_id())
                    .map_err(|e| BuildError::Usage(e.to_string()))?,
                package_id: action.plugin_id().as_str().to_owned(),
                action_name: action.action_name().to_owned(),
                version: action.version(),
                integrity_digest: action.manifest_digest(),
                manifest_root: action.plugin_root().to_owned(),
                entrypoint: action.pinned_executable().to_owned(),
                enabled: true,
            });
        }
        serde_json::json!({"id": "standalone", "kind": "plugin", "pluginId": canonical, "config": node_config})
    };
    let node_id = node
        .get("id")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("standalone");
    let workflow = serde_json::json!({"id":"standalone", "nodes":[node.clone()], "steps":[{"id":node_id,"nodeId":node_id}]});
    let bundle_dir = temporary.path().join("standalone");
    std::fs::create_dir(&bundle_dir).map_err(|e| BuildError::Usage(e.to_string()))?;
    std::fs::write(bundle_dir.join("workflow.json"), workflow.to_string())
        .map_err(|e| BuildError::Usage(e.to_string()))?;
    let empty_dir = temporary.path().join("empty");
    std::fs::create_dir(&empty_dir).map_err(|e| BuildError::Usage(e.to_string()))?;
    let catalog = noko_registry::catalog::Catalog::new(
        empty_dir.clone(),
        empty_dir.clone(),
        noko_registry::mutable::MutableRegistry::new(
            empty_dir.join("temporary-workflows"),
            empty_dir.join("t"),
        ),
    )
    .with_direct_sources(vec![noko_registry::catalog::DirectSource {
        scope: noko_registry::catalog::CatalogScope::Project,
        name: "standalone".into(),
        directory: bundle_dir,
    }]);
    let entry = catalog
        .list()
        .map_err(|e| BuildError::Resolution(ResolutionError::Catalog(e)))?
        .into_iter()
        .find(|e| {
            e.source == noko_registry::catalog::CatalogSource::Direct
                && e.candidate.workflow_name == "standalone"
        })
        .ok_or(BuildError::Resolution(ResolutionError::UnknownWorkflow))?;
    let selected = ResolvedCatalog {
        catalog: Arc::new(catalog),
        name: "standalone".into(),
        origin: entry.candidate.origin_id,
        id: noko_workflow::model::WorkflowId::new("standalone")
            .map_err(|e| BuildError::Usage(e.to_string()))?,
    };
    config.workflow_ref = WorkflowRef::Registered("standalone".into());
    let (mut execution, name, id) =
        build_with_actions(ctx, config, actions, &[], overrides, Some(selected)).await?;
    execution.temporary = Some(temporary);
    Ok((execution, name, id))
}
