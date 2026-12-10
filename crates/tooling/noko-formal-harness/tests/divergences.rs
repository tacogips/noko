use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use noko_formal_harness::adapter::{AdapterKind, Exemption};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ledger {
    divergences: Vec<Divergence>,
    needs_hooks: Vec<Hook>,
    storediff_divergences: Vec<StoreDivergence>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StoreDivergence {
    store: String,
    class_id: String,
    finding: String,
    status: String,
    source_slice: String,
    #[serde(default)]
    owner_ratification: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Divergence {
    module: String,
    function: String,
    finding: String,
    status: String,
    source_slice: String,
    #[serde(default)]
    owner_ratification: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Hook {
    module: String,
    function: String,
    status: String,
    source_slice: String,
    owner_ratification: String,
}

#[test]
fn divergence_and_hook_ledger_is_complete_and_ratified() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let path = root.join("testdata/formal/divergences.json");
    let ledger: Ledger =
        serde_json::from_slice(&std::fs::read(path).expect("read divergence ledger"))
            .expect("parse divergence ledger");
    let plugin_ledger: noko_formal_harness::plugin_ledger::Ledger = toml::from_str(
        &std::fs::read_to_string(root.join("formal/plugin-crate-coverage.toml"))
            .expect("read plugin coverage ledger"),
    )
    .expect("parse plugin coverage ledger");
    let inventory =
        std::fs::read_to_string(root.join("design-docs/specs/design-lean-verification.md"))
            .expect("read hook inventory");
    let decisions = [
        "design-docs/specs/decisions.md",
        "impl-plans/records/p7-decisions.md",
    ]
    .iter()
    .map(|path| std::fs::read_to_string(root.join(path)).expect("read decision document"))
    .collect::<Vec<_>>();
    let mut errors = Vec::new();
    let mut divergences = BTreeMap::new();
    for row in &ledger.divergences {
        let key = (row.module.as_str(), row.function.as_str());
        if divergences.insert(key, row).is_some() {
            errors.push(format!("duplicate divergence {key:?}"));
        }
        if row.source_slice.trim().is_empty() || row.finding.trim().is_empty() {
            errors.push(format!("{key:?}: missing finding or source slice"));
        }
        if !row.owner_ratification.trim().is_empty()
            && !decisions.iter().any(|text| {
                text.lines().any(|line| {
                    line.starts_with('#') && line.contains(row.owner_ratification.trim())
                })
            })
        {
            errors.push(format!(
                "{key:?}: owner decision not found in decision documents"
            ));
        }
        match row.status.as_str() {
            "ratified" if row.owner_ratification.trim().is_empty() => {
                errors.push(format!("{key:?}: missing owner ratification"));
            }
            "open" if row.owner_ratification.trim().is_empty() => {
                errors.push(format!("{key:?}: open without owner ratification"));
            }
            "open" | "ratified" | "fixed" => {}
            _ => errors.push(format!("{key:?}: invalid status {}", row.status)),
        }
    }
    let mut storediff = BTreeMap::new();
    for row in &ledger.storediff_divergences {
        let key = (row.store.as_str(), row.class_id.as_str());
        if storediff.insert(key, row).is_some() {
            errors.push(format!("duplicate storediff divergence {key:?}"));
        }
        if row.finding.trim().is_empty() || row.source_slice.trim().is_empty() {
            errors.push(format!("{key:?}: missing finding or source slice"));
        }
        if !row.owner_ratification.trim().is_empty()
            && !decisions.iter().any(|text| {
                text.lines().any(|line| {
                    line.starts_with('#') && line.contains(row.owner_ratification.trim())
                })
            })
        {
            errors.push(format!(
                "{key:?}: owner decision not found in decision documents"
            ));
        }
        match row.status.as_str() {
            "open" | "ratified" if row.owner_ratification.trim().is_empty() => {
                errors.push(format!(
                    "{key:?}: {} without owner ratification",
                    row.status
                ));
            }
            "open" | "ratified" | "fixed" => {}
            _ => errors.push(format!("{key:?}: invalid status {}", row.status)),
        }
    }
    let mut seen_storediff = BTreeSet::new();
    for store in noko_formal_harness::storediff::catalog::STORES {
        for &(class_id, finding) in store.divergences {
            let key = (store.name, class_id);
            if !seen_storediff.insert(key) {
                errors.push(format!("duplicate catalog divergence {key:?}"));
            }
            match storediff.get(&key) {
                Some(row) if row.finding == finding && row.status != "fixed" => {}
                Some(_) => {
                    errors.push(format!("{key:?}: stale finding or fixed active divergence"))
                }
                None => errors.push(format!("{key:?}: missing storediff divergence")),
            }
        }
    }
    for key in storediff.keys() {
        if !seen_storediff.contains(key) {
            errors.push(format!("{key:?}: ledger divergence has no catalog class"));
        }
    }
    let mut hooks = BTreeMap::new();
    for row in &ledger.needs_hooks {
        let key = (row.module.as_str(), row.function.as_str());
        if hooks.insert(key, row).is_some() {
            errors.push(format!("duplicate NeedsHook {key:?}"));
        }
        let entry = format!("{}/{}", row.module, row.function);
        let recorded = if row.module.starts_with("Plugins.") {
            row.owner_ratification == "D-P9-NEEDSHOOK-RATIFIED"
                && plugin_ledger.ratified_needs_hook.iter().any(|approved| {
                    approved.entry == entry && approved.decision == row.owner_ratification
                })
        } else {
            row.owner_ratification == "D-P9-O3-HOOKS-RATIFIED"
                && inventory.contains(&format!("`{}.{}`", row.module, row.function))
        };
        if !recorded {
            errors.push(format!("{key:?}: hook not in recorded owner ratification"));
        }
        if row.status != "ratified"
            || row.owner_ratification.trim().is_empty()
            || row.source_slice.trim().is_empty()
        {
            errors.push(format!(
                "{key:?}: NeedsHook requires a source slice and owner ratification"
            ));
        }
    }
    let mut seen_divergences = BTreeSet::new();
    let mut seen_hooks = BTreeSet::new();
    for entry in noko_formal_harness::adapters::entries() {
        let key = (entry.module, entry.function);
        match entry.kind {
            AdapterKind::KnownDivergence { finding, .. } => {
                seen_divergences.insert(key);
                match divergences.get(&key) {
                    Some(row) if row.finding == finding && row.status != "fixed" => {}
                    Some(_) => {
                        errors.push(format!("{key:?}: stale finding or fixed active divergence"))
                    }
                    None => errors.push(format!("{key:?}: missing divergence")),
                }
            }
            AdapterKind::Exempt(Exemption::NeedsHook { .. }) => {
                seen_hooks.insert(key);
                if !hooks.contains_key(&key) {
                    errors.push(format!("{key:?}: missing owner-ratified NeedsHook"));
                }
            }
            _ => {}
        }
    }
    for (key, row) in divergences {
        if row.status != "fixed" && !seen_divergences.contains(&key) {
            errors.push(format!("{key:?}: ledger divergence has no active adapter"));
        }
    }
    for key in hooks.keys() {
        if !seen_hooks.contains(key) {
            errors.push(format!("{key:?}: ledger NeedsHook has no active adapter"));
        }
    }
    assert!(
        errors.is_empty(),
        "divergence ledger errors:\n{}",
        errors.join("\n")
    );
}
