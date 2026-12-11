use crate::{CatalogError, ExecutionBackend};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum ModelSource {
    Default,
    Manifest,
    Reported,
    Custom,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelEntry {
    pub id: String,
    pub label: String,
    pub backend: ExecutionBackend,
    pub reasoning_efforts: Vec<String>,
    pub options: BTreeMap<String, String>,
    pub sources: BTreeSet<ModelSource>,
}
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelCatalog {
    pub models: Vec<ModelEntry>,
}
impl ModelCatalog {
    pub fn resolve(
        &self,
        backend: ExecutionBackend,
        id: &str,
    ) -> Result<&ModelEntry, CatalogError> {
        self.models
            .iter()
            .find(|m| m.backend == backend && m.id == id)
            .ok_or(CatalogError::ModelUnknown)
    }
}
/// Merge by backend and ID. A stable tie-breaker makes repeated inputs order-independent.
pub fn merge_models(
    defaults: Vec<ModelEntry>,
    manifest: Vec<ModelEntry>,
    reported: Vec<ModelEntry>,
    custom: Vec<ModelEntry>,
) -> Vec<ModelEntry> {
    let mut map: BTreeMap<(&str, String), ModelEntry> = BTreeMap::new();
    type ReportValues = BTreeMap<(&'static str, String), (String, BTreeMap<String, String>)>;
    let mut report_values: ReportValues = BTreeMap::new();
    for (source, mut entries) in [
        (ModelSource::Default, defaults),
        (ModelSource::Manifest, manifest),
        (ModelSource::Reported, reported),
        (ModelSource::Custom, custom),
    ] {
        entries.sort_by_key(|e| serde_json::to_string(e).unwrap_or_default());
        for mut entry in entries {
            if !matches!(
                entry.backend,
                ExecutionBackend::Codex | ExecutionBackend::OpenAi | ExecutionBackend::Antigravity
            ) {
                entry.reasoning_efforts.clear();
            }
            let key = (entry.backend.id(), entry.id.clone());
            if source == ModelSource::Reported {
                report_values.insert(key.clone(), (entry.label.clone(), entry.options.clone()));
            }
            entry.sources.insert(source);
            if let Some(old) = map.get_mut(&key) {
                entry.sources.extend(old.sources.iter().copied());
            }
            map.insert(key, entry);
        }
    }
    for (key, (label, options)) in report_values {
        if let Some(entry) = map.get_mut(&key) {
            entry.label = label;
            entry.options = options;
        }
    }
    map.into_values().collect()
}
