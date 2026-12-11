#[allow(dead_code)]
mod common;
#[path = "common/registry.rs"]
mod registry_common;
use registry_common::unshipped_marker_error;
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use noko_formal_harness::adapter::{AdapterKind, Exemption};
use noko_formal_harness::{adapters, registry::RegistrySnapshot};

#[test]
fn registry_exhaustive() {
    let strict = std::env::var("NOKO_FORMAL_STRICT").as_deref() == Ok("1");
    validate_registry(strict);
}

fn validate_registry(strict: bool) {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let registry = RegistrySnapshot::load(&root.join("testdata/formal/registry.json"))
        .expect("valid registry snapshot");
    let entries = adapters::grouped_entries();
    let graph = noko_archtest::metadata::WorkspaceGraph::load(&root).expect("workspace metadata");

    let expected: BTreeSet<_> = registry
        .entries
        .iter()
        .map(|e| (e.module.as_str(), e.function.as_str()))
        .collect();
    let mut actual = BTreeSet::new();
    let mut errors = Vec::new();
    let mut by_module = BTreeMap::<&str, Vec<_>>::new();
    let mut pending = 0;
    let mut needs_hook = 0;
    let mut pending_by_module = BTreeMap::<&str, usize>::new();
    for (group, entry) in &entries {
        let key = (entry.module, entry.function);
        if !actual.insert(key) {
            errors.push(format!("duplicate {key:?}"));
        }
        by_module.entry(entry.module).or_default().push(entry);
        if let Some(expected) = registry.entries.iter().find(|candidate| {
            candidate.module == entry.module && candidate.function == entry.function
        }) && expected.group != *group
        {
            errors.push(format!(
                "group mismatch: {}/{} is in {} but registry says {}",
                entry.module, entry.function, group, expected.group
            ));
        }
        if let AdapterKind::Exempt(exemption) = entry.kind {
            for field in empty_exemption_fields(exemption) {
                errors.push(format!(
                    "{}/{}: empty exemption field {field}",
                    entry.module, entry.function
                ));
            }
        }
        match entry.kind {
            AdapterKind::Pending => {
                pending += 1;
                *pending_by_module.entry(entry.module).or_default() += 1;
            }
            AdapterKind::Exempt(Exemption::NeedsHook { .. }) => needs_hook += 1,
            AdapterKind::Exempt(Exemption::Unshipped { .. }) => {
                if let Some(error) = unshipped_marker_error(entry, &graph) {
                    errors.push(error);
                }
            }
            _ => {}
        }
    }
    for key in expected.difference(&actual) {
        errors.push(format!("missing {key:?}"));
    }
    for key in actual.difference(&expected) {
        errors.push(format!("extra {key:?}"));
    }
    let mut awaiting_adapters = 0;
    for (module, module_entries) in by_module {
        let runnable = module_entries
            .iter()
            .any(|entry| entry.kind.call().is_some());
        let wholly_exempt = module_entries.iter().all(|entry| {
            matches!(
                entry.kind,
                AdapterKind::Exempt(
                    Exemption::Unshipped { .. } | Exemption::NonRuntimePolicy { .. }
                )
            )
        });
        let has_pending = module_entries
            .iter()
            .any(|entry| matches!(entry.kind, AdapterKind::Pending));
        if has_pending {
            awaiting_adapters += 1;
        }
        if missing_runnable(strict, runnable, wholly_exempt) {
            errors.push(format!("{module}: no runnable entries"));
        }
        for entry in &module_entries {
            if let AdapterKind::Exempt(Exemption::ModelHelper { covered_by }) = entry.kind
                && !module_entries
                    .iter()
                    .any(|target| target.function == covered_by && target.kind.call().is_some())
            {
                errors.push(format!(
                    "{module}/{}: helper target {covered_by} is not runnable",
                    entry.function
                ));
            }
        }
    }
    eprintln!(
        "Pending: {pending}; NeedsHook: {needs_hook}; modules awaiting adapters: {awaiting_adapters}"
    );
    for (module, count) in pending_by_module {
        eprintln!("  {module}: {count} pending");
    }
    assert!(
        errors.is_empty(),
        "registry validation failed:\n{}",
        errors.join("\n")
    );
}

fn empty_exemption_fields(exemption: Exemption) -> Vec<&'static str> {
    let fields: Vec<(&str, &str)> = match exemption {
        Exemption::ModelHelper { covered_by } => vec![("covered_by", covered_by)],
        Exemption::ModelFixture => vec![],
        Exemption::CoveredByStorediff { op } => vec![("op", op)],
        Exemption::NeedsHook {
            crate_name,
            item,
            why,
        } => vec![("crate_name", crate_name), ("item", item), ("why", why)],
        Exemption::NonRuntimePolicy { reference } => vec![("reference", reference)],
        Exemption::Unshipped {
            decision,
            ship_marker_crate,
        } => vec![
            ("decision", decision),
            ("ship_marker_crate", ship_marker_crate),
        ],
    };
    fields
        .iter()
        .filter_map(|(name, value)| value.trim().is_empty().then_some(*name))
        .collect()
}

fn missing_runnable(strict: bool, runnable: bool, wholly_exempt: bool) -> bool {
    strict && !runnable && !wholly_exempt
}

#[test]
fn strict_mode_requires_runnable_or_full_exemption() {
    assert!(!missing_runnable(false, false, false));
    assert!(missing_runnable(true, false, false));
    assert!(!missing_runnable(true, false, true));
    assert!(!missing_runnable(true, true, false));
    assert_eq!(
        empty_exemption_fields(Exemption::NeedsHook {
            crate_name: " ",
            item: "x",
            why: ""
        }),
        vec!["crate_name", "why"]
    );
}

#[test]
fn pending_shipped_modules_do_not_satisfy_strict_coverage() {
    let entries = adapters::grouped_entries();
    for module in [
        "Protocol.MeshDelegation",
        "Protocol.TailcatBotMesh",
        "Services.BotDroneLifecycle",
    ] {
        let selected: Vec<_> = entries
            .iter()
            .filter(|(_, entry)| entry.module == module)
            .collect();
        assert!(!selected.is_empty(), "missing module {module}");
        assert!(selected.iter().all(|(_, entry)| {
            matches!(entry.kind, AdapterKind::Pending) && entry.kind.call().is_none()
        }));
        let runnable = selected
            .iter()
            .any(|(_, entry)| entry.kind.call().is_some());
        let wholly_exempt = selected.iter().all(|(_, entry)| {
            matches!(
                entry.kind,
                AdapterKind::Exempt(
                    Exemption::Unshipped { .. } | Exemption::NonRuntimePolicy { .. }
                )
            )
        });
        assert!(missing_runnable(true, runnable, wholly_exempt));
    }
}
