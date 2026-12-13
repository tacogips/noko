//! Local model catalog and passive provider discovery.
use async_graphql::async_trait::async_trait;
use noko_graphql::providers as gql;
use noko_modelcatalog as catalog;
use std::{collections::BTreeMap, path::PathBuf, sync::Arc};

pub(crate) struct PathLocator(pub String);
impl catalog::BinaryLocator for PathLocator {
    fn locate(&self, binary: &str) -> Option<PathBuf> {
        let path = PathBuf::from(binary);
        if path.components().count() > 1 {
            return path.is_file().then_some(path);
        }
        std::env::split_paths(&self.0)
            .map(|p| p.join(binary))
            .find(|p| p.is_file())
    }
}
pub(crate) fn probe(env: &BTreeMap<String, String>) -> catalog::PassiveProbe {
    catalog::PassiveProbe::new(
        Arc::new(PathLocator(env.get("PATH").cloned().unwrap_or_default())),
        Arc::new(noko_procrun::SystemProcessRunner),
    )
}
pub(crate) fn backend(id: &str) -> Option<catalog::ExecutionBackend> {
    id.parse::<noko_ai_agents::core::Vendor>()
        .ok()
        .and_then(vendor_backend)
        .or_else(|| {
            catalog::ExecutionBackend::ALL
                .into_iter()
                .find(|v| v.id() == id)
        })
}
pub(crate) fn vendor_backend(v: noko_ai_agents::core::Vendor) -> Option<catalog::ExecutionBackend> {
    use noko_ai_agents::core::Vendor;
    match v {
        Vendor::CursorAcp => Some(catalog::ExecutionBackend::CursorAcp),
        Vendor::KiroAcp => Some(catalog::ExecutionBackend::KiroAcp),
        Vendor::MuseAcp => Some(catalog::ExecutionBackend::MuseAcp),
        Vendor::OpenCodeAcp => Some(catalog::ExecutionBackend::OpenCodeAcp),
        Vendor::Cursor | Vendor::CursorApi => None,
        _ => catalog::ExecutionBackend::ALL
            .into_iter()
            .find(|b| b.id() == v.as_str()),
    }
}
pub(crate) fn instance(
    id: &str,
    driver: &str,
    kind: Option<&str>,
    base_url: Option<String>,
    key: Option<String>,
    models: Vec<String>,
) -> Result<catalog::ProviderInstance, catalog::CatalogError> {
    let id = catalog::ProviderId::parse(id)?;
    let driver = backend(driver).ok_or(catalog::CatalogError::Validation("unknown_driver"))?;
    let mut provider_kind = catalog::builtin_providers()
        .into_iter()
        .find(|(b, _)| *b == driver)
        .ok_or(catalog::CatalogError::Validation("unknown_driver"))?
        .1;
    let actual = match &provider_kind {
        catalog::ProviderKind::CliAgent { .. } => "cli",
        catalog::ProviderKind::AcpAgent { .. } => "acp",
        catalog::ProviderKind::ApiKey { .. } => "api-key",
        catalog::ProviderKind::DecisionEngine { .. } => "decision-engine",
    };
    if kind.is_some_and(|k| k != actual) {
        return Err(catalog::CatalogError::Validation("provider_kind_mismatch"));
    }
    match &mut provider_kind {
        catalog::ProviderKind::ApiKey {
            base_url: url,
            api_key_env,
            ..
        } => {
            if let Some(v) = base_url {
                *url = v;
            }
            if let Some(v) = key {
                *api_key_env = catalog::EnvVarName::parse(&v)?;
            }
        }
        catalog::ProviderKind::DecisionEngine { api_key_env, .. } => {
            if base_url.is_some() {
                return Err(catalog::CatalogError::Validation("invalid_base_url"));
            }
            if let Some(v) = key {
                *api_key_env = catalog::EnvVarName::parse(&v)?;
            }
        }
        _ if base_url.is_some() || key.is_some() => {
            return Err(catalog::CatalogError::Validation(
                "invalid_provider_options",
            ));
        }
        _ => {}
    }
    let custom_models = models
        .into_iter()
        .map(|id| catalog::CustomModel {
            label: id.clone(),
            id,
            options: BTreeMap::new(),
        })
        .collect();
    let result = catalog::ProviderInstance {
        label: None,
        id,
        driver,
        kind: provider_kind,
        env: vec![],
        custom_models,
    };
    result.validate()?;
    Ok(result)
}
pub(crate) struct CatalogProviders {
    pub registry: catalog::FileProviderRegistry,
    pub probe: catalog::PassiveProbe,
    pub env: BTreeMap<String, String>,
}
impl CatalogProviders {
    fn origin() -> gql::BotOrigin {
        gql::BotOrigin {
            remote: "local".into(),
            server_id: None,
            server_name: None,
            verified: true,
            connection: "local".into(),
            observed_at: chrono::Utc::now().to_rfc3339(),
        }
    }
    fn list(&self, filter: Option<&str>) -> Result<gql::ProviderListPayload, gql::ProviderError> {
        let reports = self.registry.reports().map_err(|_| gql::ProviderError)?;
        let models = self
            .registry
            .catalog()
            .map_err(|_| gql::ProviderError)?
            .models;
        let providers = self
            .registry
            .list()
            .map_err(|_| gql::ProviderError)?
            .into_iter()
            .filter(|p| filter.is_none_or(|id| p.id.as_str() == id))
            .map(|p| {
                let report = reports.iter().find(|r| r.instance_id == p.id);
                let origin = Self::origin();
                gql::ProviderInstance {
                    instance_id: p.id.to_string(),
                    driver: p.driver.id().into(),
                    label: p.label.clone(),
                    account: None,
                    built_in: false,
                    availability: report.map(|r| {
                        match &r.availability {
                            catalog::Availability::Available => "Available",
                            catalog::Availability::MissingBinary => "MissingBinary",
                            catalog::Availability::MissingCredential => "MissingCredential",
                            catalog::Availability::Unauthenticated => "Unauthenticated",
                            catalog::Availability::Error(_) => "Error",
                        }
                        .to_owned()
                    }),
                    authentication: None,
                    version: report.and_then(|r| r.version.clone()),
                    failures: vec![],
                    probed_at: report.map(|r| r.checked_at.to_string()),
                    models: models
                        .iter()
                        .filter(|m| {
                            m.backend == p.driver
                                && (m.sources.iter().any(|s| *s != catalog::ModelSource::Custom)
                                    || p.custom_models.iter().any(|custom| custom.id == m.id))
                        })
                        .map(|m| gql::CatalogModel {
                            id: m.id.clone(),
                            label: Some(m.label.clone()),
                            sources: m
                                .sources
                                .iter()
                                .map(|s| {
                                    match s {
                                        catalog::ModelSource::Default => "Default",
                                        catalog::ModelSource::Manifest => "Manifest",
                                        catalog::ModelSource::Reported => "Reported",
                                        catalog::ModelSource::Custom => "Custom",
                                    }
                                    .to_owned()
                                })
                                .collect(),
                            reasoning_efforts: m.reasoning_efforts.clone(),
                            service_tiers: vec![],
                            modes: vec![],
                            observed_at: None,
                            origin: Some(origin.clone()),
                        })
                        .collect(),
                    origin,
                }
            })
            .collect();
        Ok(gql::ProviderListPayload {
            providers,
            origin: Some(Self::origin()),
        })
    }
}
#[async_trait]
impl gql::ProvidersProvider for CatalogProviders {
    async fn model_catalog(
        &self,
        _: &gql::BotPrincipal,
        id: Option<String>,
    ) -> Result<gql::ModelCatalogPayload, gql::ProviderError> {
        let p = self.list(id.as_deref())?;
        Ok(gql::ModelCatalogPayload {
            providers: p.providers,
            origin: p.origin,
        })
    }
    async fn providers(
        &self,
        _: &gql::BotPrincipal,
    ) -> Result<gql::ProviderListPayload, gql::ProviderError> {
        self.list(None)
    }
    async fn provider(
        &self,
        _: &gql::BotPrincipal,
        id: String,
    ) -> Result<gql::ProviderPayload, gql::ProviderError> {
        let p = self
            .list(Some(&id))?
            .providers
            .into_iter()
            .next()
            .ok_or(gql::ProviderError)?;
        Ok(gql::ProviderPayload {
            provider: p,
            origin: Some(Self::origin()),
        })
    }
    async fn refresh_providers(
        &self,
        _: &gql::BotPrincipal,
        input: gql::RefreshProvidersInput,
    ) -> Result<gql::ProviderListPayload, gql::ProviderError> {
        if input.remote.is_some() {
            return Err(gql::ProviderError);
        }
        let instances = self.registry.list().map_err(|_| gql::ProviderError)?;
        if input
            .instance_id
            .as_deref()
            .is_some_and(|id| !instances.iter().any(|p| p.id.as_str() == id))
        {
            return Err(gql::ProviderError);
        }
        for p in instances.into_iter().filter(|p| {
            input
                .instance_id
                .as_deref()
                .is_none_or(|id| id == p.id.as_str())
        }) {
            self.registry
                .record_report(self.probe.availability(&p, &self.env).await)
                .map_err(|_| gql::ProviderError)?;
        }
        self.list(input.instance_id.as_deref())
    }
    async fn save_provider_instance(
        &self,
        principal: &gql::BotPrincipal,
        input: gql::SaveProviderInstanceInput,
    ) -> Result<gql::ProviderPayload, gql::ProviderError> {
        if input.remote.is_some()
            || input.label.is_some()
            || input.account.is_some()
            || input.provider_name.is_some()
            || input.provider_proxy.is_some()
        {
            return Err(gql::ProviderError);
        }
        let p = instance(
            &input.instance_id,
            input.driver.as_deref().ok_or(gql::ProviderError)?,
            None,
            None,
            input.api_key_environment,
            input.custom_models.unwrap_or_default(),
        )
        .map_err(|_| gql::ProviderError)?;
        self.registry.save(p).map_err(|_| gql::ProviderError)?;
        self.provider(principal, input.instance_id).await
    }
    async fn remove_provider_instance(
        &self,
        _: &gql::BotPrincipal,
        input: gql::RemoveProviderInstanceInput,
    ) -> Result<gql::ProviderListPayload, gql::ProviderError> {
        if input.remote.is_some() {
            return Err(gql::ProviderError);
        }
        self.registry
            .remove(
                &catalog::ProviderId::parse(&input.instance_id).map_err(|_| gql::ProviderError)?,
            )
            .map_err(|_| gql::ProviderError)?;
        self.list(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gql::ProvidersProvider;
    use noko_ai_agents::core::Vendor;

    #[tokio::test]
    async fn empty_origins_and_unsupported_inputs() {
        let dir = tempfile::tempdir().unwrap();
        let env = BTreeMap::new();
        let adapter = CatalogProviders {
            registry: catalog::FileProviderRegistry::open(dir.path()).unwrap(),
            probe: probe(&env),
            env,
        };
        let principal = gql::BotPrincipal {
            id: "test".into(),
            locally_trusted: true,
            scope: noko_graphql::Scope::Admin,
        };
        let list = adapter.providers(&principal).await.unwrap();
        assert!(list.providers.is_empty());
        assert!(list.origin.is_some());
        let models = adapter.model_catalog(&principal, None).await.unwrap();
        assert!(models.providers.is_empty());
        assert!(models.origin.is_some());
        assert!(
            adapter
                .refresh_providers(
                    &principal,
                    gql::RefreshProvidersInput {
                        instance_id: None,
                        remote: Some("remote".into())
                    }
                )
                .await
                .is_err()
        );
        let save = gql::SaveProviderInstanceInput {
            instance_id: "fixture".into(),
            driver: Some("codex".into()),
            label: None,
            account: None,
            provider_name: None,
            provider_proxy: None,
            api_key_environment: None,
            custom_models: None,
            remote: Some("remote".into()),
        };
        assert!(
            adapter
                .save_provider_instance(&principal, save.clone())
                .await
                .is_err()
        );
        for field in 0..4 {
            let mut input = save.clone();
            input.remote = None;
            match field {
                0 => input.label = Some("label".into()),
                1 => input.account = Some("account".into()),
                2 => input.provider_name = Some("name".into()),
                _ => {
                    // An API-key driver, so only the proxy rule (not driver options) can reject.
                    input.driver = Some("openai".into());
                    input.provider_proxy = Some("https://proxy.invalid".into());
                }
            }
            assert!(
                adapter
                    .save_provider_instance(&principal, input)
                    .await
                    .is_err()
            );
        }
        assert!(
            adapter
                .remove_provider_instance(
                    &principal,
                    gql::RemoveProviderInstanceInput {
                        instance_id: "fixture".into(),
                        remote: Some("remote".into())
                    }
                )
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn non_null_provider_proxy_is_rejected_and_saves_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let env = BTreeMap::new();
        let adapter = CatalogProviders {
            registry: catalog::FileProviderRegistry::open(dir.path()).unwrap(),
            probe: probe(&env),
            env,
        };
        let principal = gql::BotPrincipal {
            id: "test".into(),
            locally_trusted: true,
            scope: noko_graphql::Scope::Admin,
        };
        let input = gql::SaveProviderInstanceInput {
            instance_id: "rejected".into(),
            driver: Some("openai".into()),
            label: None,
            account: None,
            provider_name: None,
            provider_proxy: Some("https://proxy.invalid".into()),
            api_key_environment: None,
            custom_models: None,
            remote: None,
        };
        // Control: the same driver without a proxy is accepted.
        let control = gql::SaveProviderInstanceInput {
            instance_id: "control".into(),
            provider_proxy: None,
            ..input.clone()
        };
        adapter
            .save_provider_instance(&principal, control)
            .await
            .unwrap();
        assert!(
            adapter
                .save_provider_instance(&principal, input)
                .await
                .is_err()
        );
        let ids: Vec<String> = adapter
            .registry
            .list()
            .unwrap()
            .iter()
            .map(|p| p.id.to_string())
            .collect();
        assert_eq!(ids, ["control"]);
    }

    #[test]
    fn vendor_mapping_is_explicit_for_cursor() {
        assert_eq!(
            vendor_backend(Vendor::CursorAcp),
            Some(catalog::ExecutionBackend::CursorAcp)
        );
        assert_eq!(
            vendor_backend(Vendor::MuseAcp),
            Some(catalog::ExecutionBackend::MuseAcp)
        );
        assert_eq!(vendor_backend(Vendor::Cursor), None);
        assert_eq!(vendor_backend(Vendor::CursorApi), None);
    }
}
