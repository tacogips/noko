#[allow(dead_code)]
mod common;
#[path = "common/registry.rs"]
mod registry_common;

use noko_archtest::metadata::{Package, WorkspaceGraph};
use noko_formal_harness::adapter::{AdapterEntry, AdapterKind, Exemption};
use noko_formal_harness::adapters;

#[test]
fn shipped_modules_are_pending_and_unshipped_markers_remain_guarded() {
    let modules = [
        ("Protocol.MeshDelegation", "noko-mesh", 14),
        ("Protocol.TailcatBotMesh", "noko-mesh", 22),
        ("Services.BotDroneLifecycle", "noko-orchestrator", 16),
    ];
    let entries = adapters::grouped_entries();
    for (module, marker, count) in modules {
        let selected: Vec<_> = entries
            .iter()
            .filter(|(_, entry)| entry.module == module)
            .collect();
        assert_eq!(selected.len(), count);
        for (_, entry) in selected {
            assert!(matches!(entry.kind, AdapterKind::Pending));
        }
        let synthetic = AdapterEntry {
            module,
            function: "synthetic",
            kind: AdapterKind::Exempt(Exemption::Unshipped {
                decision: "synthetic decision",
                ship_marker_crate: marker,
            }),
        };
        let absent = WorkspaceGraph::new(vec![]);
        let present = WorkspaceGraph::new(vec![Package {
            name: marker.into(),
            path: "synthetic".into(),
            dependencies: vec![],
        }]);
        assert!(registry_common::unshipped_marker_error(&synthetic, &absent).is_none());
        let error = registry_common::unshipped_marker_error(&synthetic, &present)
            .expect("shipped marker must invalidate exemption");
        assert!(error.contains(module) && error.contains(marker));
    }
}
