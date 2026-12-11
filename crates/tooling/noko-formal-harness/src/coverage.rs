//! Human-readable adapter coverage report.
use crate::adapter::{AdapterKind, Exemption};
use std::collections::BTreeMap;

/// Render per-module runnable, exemption, pending, and vector totals.
pub fn report(root: &std::path::Path) -> String {
    let mut modules: BTreeMap<&str, BTreeMap<&str, usize>> = BTreeMap::new();
    for entry in crate::adapters::entries() {
        let category = match entry.kind {
            AdapterKind::Pending => "pending",
            AdapterKind::Exempt(exemption) => match exemption {
                Exemption::ModelHelper { .. } => "model-helper",
                Exemption::ModelFixture => "fixture",
                Exemption::CoveredByStorediff { .. } => "storediff",
                Exemption::NeedsHook { .. } => "needs-hook",
                Exemption::NonRuntimePolicy { .. } => "policy",
                Exemption::Unshipped { .. } => "unshipped",
            },
            _ => "runnable",
        };
        *modules
            .entry(entry.module)
            .or_default()
            .entry(category)
            .or_default() += 1;
    }
    let mut output = String::from("module | runnable | exemptions | pending | vectors\n");
    for (module, counts) in modules {
        let vectors =
            std::fs::read_to_string(root.join("testdata/formal").join(format!("{module}.jsonl")))
                .map_or(0, |s| s.lines().count());
        let exemptions = counts
            .iter()
            .filter(|(k, _)| **k != "pending" && **k != "runnable")
            .map(|(k, v)| format!("{k}:{v}"))
            .collect::<Vec<_>>()
            .join(", ");
        output.push_str(&format!(
            "{module} | {} | {exemptions} | {} | {vectors}\n",
            counts.get("runnable").unwrap_or(&0),
            counts.get("pending").unwrap_or(&0)
        ));
    }
    output
}
