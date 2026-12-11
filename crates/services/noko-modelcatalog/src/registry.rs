use crate::{
    CatalogError, ModelCatalog, ModelEntry, ModelSource, ProviderId, ProviderInstance,
    ProviderReport, manifest_models, merge_models,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};
#[derive(Default, Serialize, Deserialize)]
struct State {
    instances: BTreeMap<ProviderId, ProviderInstance>,
    reports: BTreeMap<ProviderId, ProviderReport>,
}
pub struct FileProviderRegistry {
    root: PathBuf,
}
impl FileProviderRegistry {
    pub fn open(app_root: &Path) -> Result<Self, CatalogError> {
        std::fs::create_dir_all(app_root).map_err(|e| CatalogError::Filesystem(e.to_string()))?;
        Ok(Self {
            root: app_root.to_owned(),
        })
    }
    fn locked<T>(
        &self,
        write: bool,
        f: impl FnOnce(&mut State) -> Result<T, CatalogError>,
    ) -> Result<T, CatalogError> {
        let lock = noko_flock::LockFile::open(&self.root.join("providers.lock"))
            .map_err(|e| CatalogError::Filesystem(e.to_string()))?;
        lock.lock(noko_flock::LockMode::Exclusive)
            .map_err(|e| CatalogError::Filesystem(e.to_string()))?;
        let path = self.root.join("providers.json");
        let mut state = if path.exists() {
            let check = noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            };
            let bytes = noko_fsafe::read_private(&path, 8 * 1024 * 1024, &check)
                .map_err(|e| CatalogError::Filesystem(e.to_string()))?;
            serde_json::from_slice(&bytes)?
        } else {
            State::default()
        };
        let result = f(&mut state)?;
        if write {
            let bytes = serde_json::to_vec(&state)?;
            noko_fsafe::write_private(&path, &bytes)
                .map_err(|e| CatalogError::Filesystem(e.to_string()))?;
        }
        Ok(result)
    }
    pub fn save(&self, instance: ProviderInstance) -> Result<(), CatalogError> {
        instance.validate()?;
        self.locked(true, |state| {
            if state
                .instances
                .get(&instance.id)
                .is_some_and(|old| old.driver != instance.driver)
            {
                state.reports.remove(&instance.id);
            }
            state.instances.insert(instance.id.clone(), instance);
            Ok(())
        })
    }
    pub fn remove(&self, id: &ProviderId) -> Result<(), CatalogError> {
        self.locked(true, |state| {
            state.instances.remove(id);
            state.reports.remove(id);
            Ok(())
        })
    }
    pub fn list(&self) -> Result<Vec<ProviderInstance>, CatalogError> {
        self.locked(false, |s| Ok(s.instances.values().cloned().collect()))
    }
    pub fn get(&self, id: &ProviderId) -> Result<Option<ProviderInstance>, CatalogError> {
        self.locked(false, |s| Ok(s.instances.get(id).cloned()))
    }
    pub fn reports(&self) -> Result<Vec<ProviderReport>, CatalogError> {
        self.locked(false, |s| Ok(s.reports.values().cloned().collect()))
    }
    pub fn record_report(&self, report: ProviderReport) -> Result<(), CatalogError> {
        self.locked(true, |s| {
            if !s
                .instances
                .get(&report.instance_id)
                .is_some_and(|i| i.driver == report.driver)
            {
                return Err(CatalogError::Validation("provider_report_mismatch"));
            }
            s.reports.insert(report.instance_id.clone(), report);
            Ok(())
        })
    }
    pub fn catalog(&self) -> Result<ModelCatalog, CatalogError> {
        self.locked(false, |s| {
            let reported = s
                .reports
                .values()
                .flat_map(|r| {
                    r.reported_models
                        .iter()
                        .filter(|m| m.backend == r.driver)
                        .cloned()
                })
                .collect();
            let custom = s
                .instances
                .values()
                .flat_map(|i| {
                    i.custom_models.iter().map(|m| ModelEntry {
                        id: m.id.clone(),
                        label: m.label.clone(),
                        backend: i.driver,
                        reasoning_efforts: vec![],
                        options: m.options.clone(),
                        sources: BTreeSet::from([ModelSource::Custom]),
                    })
                })
                .collect();
            Ok(ModelCatalog {
                models: merge_models(vec![], manifest_models(), reported, custom),
            })
        })
    }
}
