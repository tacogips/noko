use super::*;
use crate::workflow_ops::PinnedWorkflow;
use noko_registry::{catalog::Catalog, mutable::MutableRegistry};
use noko_workflow::{model::PluginId, validate::PluginCatalog};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn synthetic_registry_applies_and_refuses_unattributed_replays() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(base.join("project")).unwrap();
    fs::create_dir(base.join("home")).unwrap();
    fs::create_dir(root.join("sample")).unwrap();
    let raw = br#"{"id":"sample","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"},{"id":"work","kind":"agent"}],"steps":[{"id":"ctx","nodeId":"context"},{"id":"run","nodeId":"work"}]}"#;
    fs::write(root.join("sample/workflow.json"), raw).unwrap();
    let store =
        || MutableRegistry::with_history_home(root.clone(), base.clone(), base.join("home"));
    let opened = store().open("sample", &|_| true).unwrap();
    let document = Document::from_bundle(&opened.bundle).unwrap();
    let grant = WorkflowOpsGrant {
        owner: "owner".into(),
        workflow_id: WorkflowId::new("sample").unwrap(),
        pinned: Some(PinnedWorkflow {
            origin_id: opened.origin_id,
            mutable_registry_digest: opened.mutable_registry_digest,
            definition_revision: opened.definition_revision,
        }),
        allowed: BTreeSet::from([ID.into()]),
        create: None,
        private: None,
        nested_depth_remaining: 0,
    };
    let pin = grant.pinned.as_ref().unwrap();
    let context = json!({"status":"ok","baseRevision":pin.definition_revision,"originId":pin.origin_id,"definition":document.authored_view().unwrap(),"evidence":[{"id":"failure"}]});
    let proposal = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"add","path":"/workflow.json/description","value":"improved"}]});
    let service = RegistryService::with_catalog(
        store(),
        Catalog::new(base.join("project"), base.clone(), store()),
    );
    let ceiling = ScopeSet::new([ID]).unwrap();
    let catalog = PluginCatalog {
        allowed: BTreeSet::from([PluginId::new("noko/improve-workflow-context").unwrap()]),
    };
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let extra = BTreeSet::new();
    let run = |proposal: &Value, origin: &str, active: &dyn Fn(&str) -> bool| {
        execute(
            &service,
            &|id| active(id),
            ApplyInvocation {
                grant: &grant,
                ceiling: &ceiling,
                owner: "owner",
                workflow: &grant.workflow_id,
                origin,
                pinned: &document,
                context_step: "ctx",
                context_node: "context",
                context: &context,
                proposal,
                extra_excluded: &extra,
                validation: &validation,
            },
        )
    };
    assert!(run(&proposal, &pin.origin_id, &|_| false).is_err());
    let recursion = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"replace","path":"/workflow.json/nodes/0/pluginId","value":"noko/other"}]});
    assert_eq!(
        run(&recursion, &pin.origin_id, &|_| true).unwrap()["reason"],
        "targetsImprovementNode"
    );
    let mut excluded_context = context.clone();
    excluded_context["excludedNodeIds"] = json!(["work"]);
    let target_excluded = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"replace","path":"/workflow.json/nodes/1/kind","value":"command"}]});
    let denied = execute(
        &service,
        &|_| true,
        ApplyInvocation {
            grant: &grant,
            ceiling: &ceiling,
            owner: "owner",
            workflow: &grant.workflow_id,
            origin: &pin.origin_id,
            pinned: &document,
            context_step: "ctx",
            context_node: "context",
            context: &excluded_context,
            proposal: &target_excluded,
            extra_excluded: &extra,
            validation: &validation,
        },
    )
    .unwrap();
    assert_eq!(denied["reason"], "targetsImprovementNode");
    let invalid = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"replace","path":"/workflow.json/steps/1/nodeId","value":"missing"}]});
    assert_eq!(
        run(&invalid, &pin.origin_id, &|_| true).unwrap()["reason"],
        "invalidWorkflow"
    );
    assert_eq!(fs::read(root.join("sample/workflow.json")).unwrap(), raw);
    let first = run(&proposal, &pin.origin_id, &|_| true).unwrap();
    assert_eq!(first["status"], "applied");
    let current = fs::read(root.join("sample/workflow.json")).unwrap();
    assert_eq!(
        run(&proposal, &pin.origin_id, &|_| true).unwrap()["reason"],
        "definition_conflict"
    );
    assert_eq!(
        fs::read(root.join("sample/workflow.json")).unwrap(),
        current
    );
    assert!(run(&proposal, "foreign", &|_| true).is_err());
    let other = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"add","path":"/workflow.json/description","value":"other"}]});
    assert_eq!(
        run(&other, &pin.origin_id, &|_| true).unwrap()["reason"],
        "definition_conflict"
    );
    assert_eq!(
        fs::read(root.join("sample/workflow.json")).unwrap(),
        current
    );
}
