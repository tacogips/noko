use noko_registry::bundle::{
    loader::AuthoredOverlay,
    noderef::{NodeRefError, SharedNodeSource},
    resolved::{BundleError, BundleSource, load_bundle},
};
use serde_json::{Value, json};
use std::{cell::Cell, collections::BTreeMap, path::PathBuf};

struct Shared {
    active: bool,
    reads: Cell<usize>,
}

#[test]
fn resolved_bundle_opens_from_pinned_scope_after_path_replacement() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let scope = base.join("scope");
    std::fs::create_dir_all(scope.join("item")).unwrap();
    std::fs::write(scope.join("item/workflow.json"), r#"{"id":"original"}"#).unwrap();
    let pinned = noko_fsafe::Root::open(&scope, true, None).unwrap();
    std::fs::rename(&scope, base.join("old")).unwrap();
    std::fs::create_dir_all(scope.join("item")).unwrap();
    std::fs::write(scope.join("item/workflow.json"), r#"{"id":"replacement"}"#).unwrap();
    assert!(BundleSource::pinned(&pinned, "../scope/item").is_err());
    let source = BundleSource::pinned(&pinned, "item").unwrap();
    let shared = Shared {
        active: true,
        reads: Cell::new(0),
    };
    let bundle = load_bundle(source, None, None, 4096, &shared, |_| unreachable!()).unwrap();
    assert_eq!(bundle.workflow.id.to_string(), "original");
}
impl SharedNodeSource for Shared {
    fn check_activation(&self, _: &str) -> Result<(), NodeRefError> {
        if self.active {
            Ok(())
        } else {
            Err(NodeRefError::Source("inactive".into()))
        }
    }
    fn load_node(&self, _: &str, _: &str) -> Result<Value, NodeRefError> {
        self.reads.set(self.reads.get() + 1);
        Ok(json!({"nodeType":"agent", "promptTemplate":"detached"}))
    }
}
fn overlay(dir: &str, files: &[(&str, &str)]) -> BundleSource {
    BundleSource::overlay(
        PathBuf::from(dir),
        AuthoredOverlay::new(
            files
                .iter()
                .map(|(k, v)| ((*k).into(), v.as_bytes().to_vec()))
                .collect::<BTreeMap<_, _>>(),
        )
        .unwrap(),
    )
    .unwrap()
}
#[test]
fn resolved_bundle_reads_inherited_assets_from_their_own_layer() {
    let shared = Shared {
        active: true,
        reads: Cell::new(0),
    };
    let root = overlay(
        "/child",
        &[
            ("workflow.json", r#"{"id":"child","extends":"base"}"#),
            ("nodes/worker.json", r#"{"promptTemplate":"wrong"}"#),
        ],
    );
    let bundle = load_bundle(root, None, None, 4096, &shared, |_| Ok(overlay("/base", &[("workflow.json", r#"{"id":"base","nodeRegistry":[{"id":"worker","nodeFile":"nodes/worker.json"}]}"#), ("nodes/worker.json", r#"{"nodeType":"agent","promptTemplateFile":"prompts/main.md"}"#), ("prompts/main.md", "base prompt")]))).unwrap();
    assert_eq!(
        bundle.node_payloads.values().next().unwrap()["promptTemplate"],
        "base prompt"
    );
}
#[test]
fn resolved_bundle_overlay_missing_does_not_fallback_and_shared_checks_activation_first() {
    let tmp = tempfile::tempdir().unwrap();
    std::fs::write(tmp.path().join("node.json"), r#"{"nodeType":"agent"}"#).unwrap();
    let shared = Shared {
        active: false,
        reads: Cell::new(0),
    };
    let root = overlay(
        tmp.path().canonicalize().unwrap().to_str().unwrap(),
        &[(
            "workflow.json",
            r#"{"id":"x","nodeRegistry":[{"id":"aa","nodeFile":"node.json"}]}"#,
        )],
    );
    assert!(matches!(
        load_bundle(root, None, None, 4096, &shared, |_| unreachable!()),
        Err(BundleError::Load(_))
    ));
    let root = overlay(
        "/detached",
        &[(
            "workflow.json",
            r#"{"id":"x","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"shared","nodeId":"bb"}}]}"#,
        )],
    );
    assert!(matches!(
        load_bundle(root, None, None, 4096, &shared, |_| unreachable!()),
        Err(BundleError::Shared(_))
    ));
    assert_eq!(shared.reads.get(), 0);
}

#[test]
fn resolved_bundle_rejects_unresolved_shared_prompt_assets_and_ambiguous_node_sources() {
    struct SharedPrompt;
    impl SharedNodeSource for SharedPrompt {
        fn check_activation(&self, _: &str) -> Result<(), NodeRefError> {
            Ok(())
        }
        fn load_node(&self, _: &str, _: &str) -> Result<Value, NodeRefError> {
            Ok(
                json!({"nodeType":"agent", "promptVariants":{"default":{"promptTemplateFile":"prompt.md"}}}),
            )
        }
    }
    let source = r#"{"id":"x","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"shared","nodeId":"bb"}}]}"#;
    let root = overlay(
        "/child",
        &[("workflow.json", source), ("prompt.md", "wrong")],
    );
    assert!(matches!(
        load_bundle(root, None, None, 4096, &SharedPrompt, |_| unreachable!()),
        Err(BundleError::Shared(NodeRefError::Source(message))) if message == "shared asset origin unavailable"
    ));
    let source = r#"{"id":"x","nodeRegistry":[{"id":"aa","nodeFile":"node.json","nodeRef":{"workflowId":"shared","nodeId":"bb"}}]}"#;
    let root = overlay("/child", &[("workflow.json", source), ("node.json", "{}")]);
    assert!(matches!(
        load_bundle(root, None, None, 4096, &SharedPrompt, |_| unreachable!()),
        Err(BundleError::InvalidPayload)
    ));
}
