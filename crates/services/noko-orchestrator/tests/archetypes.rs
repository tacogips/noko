use noko_orchestrator::{
    archetypes::{
        ArchetypeKind, Archetypes, DistillProposals, ResearchAnswer, RouteDecision, TurnKind,
    },
    resolver::derive_caps,
};
use serde_json::json;
#[test]
fn all_archetypes_validate() {
    assert_eq!(Archetypes::load().unwrap().all().len(), 8);
}
#[test]
fn readonly_archetypes_are_readonly() {
    let a = Archetypes::load().unwrap();
    for v in a
        .all()
        .iter()
        .enumerate()
        .filter_map(|(i, v)| (i != 3).then_some(v))
    {
        assert!(!derive_caps(v).is_mutating());
    }
}
#[test]
fn code_task_is_mutating() {
    assert!(derive_caps(Archetypes::load().unwrap().get(ArchetypeKind::CodeTask)).writes_workspace);
}
fn route() -> serde_json::Value {
    json!({"kind":"Task","archetype":null,"workflow_hint":null,"generate":false,"followup_of":[],"needs_mutation":false})
}
#[test]
fn turn_outputs_reject_unknown_fields() {
    assert!(serde_json::from_value::<RouteDecision>(route()).is_ok());
    assert!(serde_json::from_value::<ResearchAnswer>(json!({"answer_markdown":"x","cited_doc_keys":[],"needs_research_drone":false,"research_plan":""})).is_ok());
    let mut v = route();
    v["unknown"] = json!(true);
    assert!(serde_json::from_value::<RouteDecision>(v).is_err());
    assert!(serde_json::from_value::<ResearchAnswer>(json!({"answer_markdown":"x","cited_doc_keys":[],"needs_research_drone":false,"research_plan":"","extra":1})).is_err());
}
#[test]
fn route_followups_capped_at_8() {
    let mut v = route();
    v["followup_of"] = json!(vec!["018f0000-0000-7000-8000-000000000000"; 8]);
    assert!(serde_json::from_value::<RouteDecision>(v.clone()).is_ok());
    v["followup_of"] = json!(vec!["018f0000-0000-7000-8000-000000000000"; 9]);
    assert!(serde_json::from_value::<RouteDecision>(v).is_err());
}
#[test]
fn distill_proposals_bounds_enforced() {
    let valid = json!({"title":"a".repeat(200),"body_markdown":"","notebook":"n","tags":[]});
    assert!(serde_json::from_value::<DistillProposals>(json!({"proposals":vec![valid;8]})).is_ok());
    let p = json!({"title":"a".repeat(201),"body_markdown":"","notebook":"n","tags":[]});
    assert!(serde_json::from_value::<DistillProposals>(json!({"proposals":[p]})).is_err());
    assert!(serde_json::from_value::<DistillProposals>(json!({"proposals":vec![json!({"title":"x","body_markdown":"","notebook":"n","tags":[]});9]})).is_err());
}

#[test]
fn distill_tags_validate_class_and_value() {
    let proposal = |tag: serde_json::Value| json!({"proposals":[{"title":"title","body_markdown":"body","notebook":"notes","tags":[tag]}]});
    for value in ["".to_string(), " ".into(), "x".repeat(257), "a\nb".into()] {
        assert!(
            serde_json::from_value::<DistillProposals>(proposal(
                json!({"class":"Topic","value":value})
            ))
            .is_err()
        );
    }
    assert!(
        serde_json::from_value::<DistillProposals>(proposal(
            json!({"class":{"Custom":"Invalid"},"value":"ok"})
        ))
        .is_err()
    );
    assert!(
        serde_json::from_value::<DistillProposals>(proposal(
            json!({"class":"Topic","value":"x".repeat(256)})
        ))
        .is_ok()
    );
}

#[test]
fn archetype_binds_validated_execution_payload() {
    let bound = Archetypes::load()
        .unwrap()
        .bind(
            ArchetypeKind::ReadonlyQa,
            noko_workflow::instance::Backend::CodexAgent,
            " test-model ",
        )
        .unwrap();
    let payload = bound.payloads.values().next().unwrap();
    assert_eq!(payload["executionBackend"], "codex-agent");
    assert_eq!(payload["model"], "test-model");
    assert_eq!(payload["promptTemplate"], "{{variables.prompt}}");
    assert!(bound.definition["nodes"][0].get("backend").is_none());
    assert!(
        Archetypes::load()
            .unwrap()
            .bind(
                ArchetypeKind::ReadonlyQa,
                noko_workflow::instance::Backend::CodexAgent,
                " "
            )
            .is_err()
    );
}

#[test]
fn turn_workflows_bind_validated_execution_payloads() {
    let archetypes = Archetypes::load().unwrap();
    for kind in [
        TurnKind::Route,
        TurnKind::GenerateWorkflow,
        TurnKind::ResearchAnswer,
        TurnKind::Distill,
    ] {
        let bound = archetypes
            .bind_turn(
                kind,
                noko_workflow::instance::Backend::CodexAgent,
                "turn-model",
            )
            .unwrap();
        let payload = bound.payloads.values().next().unwrap();
        assert_eq!(payload["executionBackend"], "codex-agent");
        assert_eq!(payload["model"], "turn-model");
        assert_eq!(payload["promptTemplate"], "{{variables.prompt}}");
    }
}

#[test]
fn archetype_tools_and_sandboxes_match_supported_policies() {
    let archetypes = Archetypes::load().unwrap();
    let node = |kind| archetypes.get(kind)["nodes"][0].clone();
    let qa = node(ArchetypeKind::ReadonlyQa);
    let web = node(ArchetypeKind::WebResearch);
    let shell = node(ArchetypeKind::ShellCheck);
    let code = node(ArchetypeKind::CodeTask);
    assert_eq!(qa["agentSandbox"], "read-only");
    assert_eq!(qa["agentToolPolicy"]["preset"], "none");
    assert_eq!(web["agentSandbox"], "read-only");
    assert_eq!(web["agentToolPolicy"]["preset"], "web-search");
    assert_eq!(shell["agentSandbox"], "read-only");
    assert_eq!(shell["agentToolPolicy"]["preset"], "shell-readonly");
    assert_ne!(shell["agentToolPolicy"], qa["agentToolPolicy"]);
    assert_eq!(code["agentSandbox"], "workspace-write");
}

#[test]
fn web_research_rejects_cursor_binding() {
    use noko_workflow::instance::Backend;
    let archetypes = Archetypes::load().unwrap();
    for vendor in [
        Backend::Cursor,
        Backend::CursorCliAgent,
        Backend::KiroAcpAgent,
        Backend::MuseAcpAgent,
        Backend::OpenCodeAcpAgent,
        Backend::PiRpcAgent,
    ] {
        let name = format!("{vendor:?}");
        let error = archetypes
            .bind(ArchetypeKind::WebResearch, vendor, "model")
            .unwrap_err();
        assert!(error.contains("web-research"));
        assert!(error.contains(&name));
    }
}

#[test]
fn shell_check_accepts_muse_binding() {
    let bound = Archetypes::load()
        .unwrap()
        .bind(
            ArchetypeKind::ShellCheck,
            noko_workflow::instance::Backend::MuseAcpAgent,
            "muse",
        )
        .unwrap();
    let payload = bound.payloads.values().next().unwrap();
    assert_eq!(payload["executionBackend"], "muse-acp-agent");
}

#[test]
fn shell_check_rejects_backends_without_shell_support() {
    use noko_workflow::instance::Backend;
    let archetypes = Archetypes::load().unwrap();
    for vendor in [
        Backend::Cursor,
        Backend::OpenAi,
        Backend::Anthropic,
        Backend::Gemini,
    ] {
        let name = format!("{vendor:?}");
        let error = archetypes
            .bind(ArchetypeKind::ShellCheck, vendor, "model")
            .unwrap_err();
        assert!(error.contains("shell-check"));
        assert!(error.contains(&name));
    }
}
