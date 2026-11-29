//! Deterministic projection of store deliverables from node output.
use noko_workflow::handover::DeliverableProjection;
use serde_json::Value;
use std::collections::BTreeSet;

/// A store record identified by output fields.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct StoreDeliverable {
    pub store: String,
    pub instance: Option<String>,
    pub id: String,
    pub local_only: bool,
}
/// Projects declarative output fields and recognized local store outputs.
pub struct DeliverableCollector;
impl DeliverableCollector {
    /// Collect unique deliverables in sorted order. Missing or non-string fields are ignored.
    #[must_use]
    pub fn collect(
        plugin: &str,
        output: &Value,
        projections: &[DeliverableProjection],
    ) -> Vec<StoreDeliverable> {
        let mut result = BTreeSet::new();
        for projection in projections {
            if projection.store.starts_with("kaiba/") {
                continue;
            }
            let instance = projection
                .instance_field
                .as_ref()
                .and_then(|field| output.get(field))
                .and_then(Value::as_str)
                .map(str::to_owned);
            if projection.instance_field.is_some() && instance.is_none() {
                continue;
            }
            for field in &projection.id_fields {
                if let Some(id) = output
                    .get(field)
                    .and_then(Value::as_str)
                    .filter(|id| !id.is_empty())
                {
                    result.insert(StoreDeliverable {
                        store: projection.store.clone(),
                        instance: instance.clone(),
                        id: id.to_owned(),
                        local_only: false,
                    });
                }
            }
        }
        let local_store = ["noko/memory-", "noko/kv-", "riela/memory-", "riela/kv-"]
            .iter()
            .any(|prefix| plugin.starts_with(prefix));
        if local_store {
            for field in ["id", "key"] {
                if let Some(id) = output
                    .get(field)
                    .and_then(Value::as_str)
                    .filter(|id| !id.is_empty())
                {
                    result.insert(StoreDeliverable {
                        store: plugin.to_owned(),
                        instance: None,
                        id: id.to_owned(),
                        local_only: true,
                    });
                }
            }
        }
        result.into_iter().collect()
    }
}
