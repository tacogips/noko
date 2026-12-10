use noko_orchestrator::{
    archetypes::{ArchetypeKind, RouteDecision, RouteKind},
    caps::WorkflowOrigin,
    launcher::{CatalogEntry, WorkflowCatalogPort},
    resolver::{ResolveRequest, derive_caps, effective_policy, resolve},
};
use noko_tasks::{PluginTier, TopicConfig, TopicId, TopicKind, TopicSandboxCeiling};
use serde_json::{Value, json};
struct Catalog(bool);
impl WorkflowCatalogPort for Catalog {
    fn list(&self) -> Vec<CatalogEntry> {
        vec![]
    }
    fn load(&self, id: &str) -> Option<(Value, String)> {
        (self.0 && id=="preferred").then(|| (json!({"id":"preferred","nodes":[{"id":"one","kind":"agent","agentSandbox":"read-only"}]}),String::new()))
    }
}
fn topic() -> TopicConfig {
    TopicConfig {
        id: TopicId::new("topic:test").unwrap(),
        kind: TopicKind::General,
        memory_id: "topic-test".into(),
        delegatable_tags: vec![],
        allow_delegate_nodes: None,
        sandbox_ceiling: Default::default(),
        preferred_workflows: vec!["preferred".into()],
        autonomous_pool: None,
    }
}
fn route() -> RouteDecision {
    RouteDecision {
        kind: RouteKind::Task,
        archetype: Some(ArchetypeKind::ReadonlyQa),
        workflow_hint: None,
        generate: false,
        followup_of: vec![],
        needs_mutation: false,
    }
}
fn request<'a>(catalog: &'a dyn WorkflowCatalogPort) -> ResolveRequest<'a> {
    ResolveRequest {
        topic: topic(),
        workflow_hint: None,
        route: Some(route()),
        persona_allow_generation: false,
        catalog,
        generated: None,
    }
}
#[test]
fn registered_preferred_over_archetype() {
    assert_eq!(
        resolve(request(&Catalog(true))).unwrap().origin,
        WorkflowOrigin::Registered
    );
}
#[test]
fn archetype_used_when_no_registered_match() {
    assert_eq!(
        resolve(request(&Catalog(false))).unwrap().origin,
        WorkflowOrigin::Archetype
    );
}
#[test]
fn generated_only_when_route_requests_and_persona_allows() {
    let c = Catalog(false);
    let mut r = request(&c);
    r.route.as_mut().unwrap().archetype = None;
    r.generated = Some(json!({"id":"g","nodes":[{"id":"one","kind":"agent"}]}));
    assert!(resolve(r).is_err());
    for (generate, allowed, expected) in [
        (true, false, false),
        (false, true, false),
        (true, true, true),
    ] {
        let mut r = request(&c);
        r.route.as_mut().unwrap().archetype = None;
        r.route.as_mut().unwrap().generate = generate;
        r.persona_allow_generation = allowed;
        r.generated = Some(json!({"id":"g","nodes":[{"id":"one","kind":"agent"}]}));
        assert_eq!(resolve(r).is_ok(), expected);
    }
}
#[test]
fn caps_derived_not_trusted() {
    assert!(derive_caps(&json!({"nodes":[{"kind":"agent","agentSandbox":"workspace-write"}],"caps":{"writes_workspace":false}})).writes_workspace);
}
#[test]
fn unknown_node_kind_fails_closed_mutating() {
    let c = derive_caps(&json!({"nodes":[{"kind":"unknown","agentSandbox":"read-only"}]}));
    assert!(c.writes_workspace && c.runs_mutating_command && c.mutating_plugin);
}
#[test]
fn effective_policy_never_widens() {
    let a = TopicSandboxCeiling {
        allowed_executables: Some(vec!["a".into(), "b".into()]),
        denied_executables: vec![],
        max_tier: Some(PluginTier::Write),
    };
    let b = TopicSandboxCeiling {
        allowed_executables: Some(vec!["b".into(), "c".into()]),
        denied_executables: vec!["b".into()],
        max_tier: Some(PluginTier::Read),
    };
    let p = effective_policy(&a, &b, &Default::default());
    assert_eq!(p.allowed_executables, Some(vec![]));
    assert_eq!(p.max_tier, Some(PluginTier::Read));
}
#[test]
fn invalid_generated_workflow_rejected() {
    let c = Catalog(false);
    let mut r = request(&c);
    r.route.as_mut().unwrap().archetype = None;
    r.route.as_mut().unwrap().generate = true;
    r.persona_allow_generation = true;
    r.generated = Some(json!({"invalid":true}));
    assert!(resolve(r).is_err());
}

#[test]
fn caps_fail_closed_for_overrides_and_untrusted_tiers() {
    let step_override = json!({"nodes":[{"id":"n","kind":"agent","agentSandbox":"read-only"}],"steps":[{"id":"s","nodeId":"n","agentSandbox":"workspace-write"}]});
    assert!(derive_caps(&step_override).writes_workspace);
    let claimed_read = json!({"nodes":[{"kind":"plugin","pluginId":"noko-example-writer","tier":"read","agentSandbox":"read-only"}]});
    assert!(derive_caps(&claimed_read).mutating_plugin);
    let command = json!({"nodes":[{"kind":"command","command":"/bin/noko-test-writer --send","sandbox":{"backend":"seatbelt"}}]});
    assert!(derive_caps(&command).mutating_plugin);
    let mount = json!({"nodes":[{"kind":"agent","agentSandbox":"read-only","sandbox":{"backend":"container","container":{"mounts":[{"readOnly":false}]}}}]});
    assert!(derive_caps(&mount).writes_workspace);
    let registry =
        json!({"nodes":[],"nodeRegistry":[{"kind":"unknown","agentSandbox":"read-only"}]});
    assert!(derive_caps(&registry).mutating_plugin);
}

#[test]
fn read_only_agent_requires_safe_tool_policy() {
    let node = |policy: Value| json!({"nodes":[{"kind":"agent", "agentSandbox":"read-only", "agentToolPolicy": policy}]});
    assert!(!derive_caps(&node(json!({"preset":"none"}))).writes_workspace);
    assert!(derive_caps(&node(json!({"preset":"none","mode":"backend-default"}))).writes_workspace);
    assert!(
        derive_caps(&node(
            json!({"preset":"none","codexArguments":["--dangerous"]})
        ))
        .writes_workspace
    );
    assert!(
        derive_caps(&json!({"nodes":[{"kind":"agent","agentSandbox":"read-only"}]}))
            .writes_workspace
    );
}

#[test]
fn non_agent_read_only_requires_os_sandbox() {
    let caps = derive_caps(
        &json!({"nodes":[{"kind":"command","command":"rm -rf .","agentSandbox":"read-only"}]}),
    );
    assert!(caps.writes_workspace && caps.runs_mutating_command);
}

#[test]
fn unsafe_sandbox_network_credentials_and_containers_require_approval() {
    let safe = json!({"backend":"seatbelt", "networkPolicy":"denied"});
    let caps = |sandbox: Value, container: Option<Value>| {
        let mut node = json!({"kind":"command", "command":"sh -c 'curl -X POST example.invalid'", "sandbox":sandbox});
        if let Some(container) = container {
            node["container"] = container;
        }
        derive_caps(&json!({"nodes":[node]}))
    };
    let safe_caps = caps(safe.clone(), None);
    assert!(!safe_caps.writes_workspace && !safe_caps.runs_mutating_command);
    for sandbox in [
        json!({"backend":"container", "container":{}}),
        json!({"backend":"container"}),
        json!({"backend":"seatbelt", "networkPolicy":"egress-allowed"}),
        json!({"backend":"seatbelt", "credentials":[{"source":"/tmp/credential", "homePath":".config/credential"}]}),
        json!({"backend":"seatbelt", "credentialPaths":["/tmp/credential"]}),
        json!({"backend":"seatbelt", "credentialEnvironment":{"TOKEN":"secret-ref"}}),
        json!({"backend":"seatbelt", "unknown":true}),
    ] {
        let result = caps(sandbox, None);
        assert!(result.writes_workspace && result.runs_mutating_command);
    }
    for container in [
        json!({}),
        json!({"networkPolicy":"denied", "mounts":[{"source":"/tmp/a", "target":"/tmp/a", "readOnly":false}]}),
    ] {
        let result = caps(safe.clone(), Some(container));
        assert!(result.writes_workspace && result.runs_mutating_command);
    }
}

#[test]
fn workflow_execution_defaults_fail_closed() {
    for (key, value) in [
        ("agentSandbox", json!("read-only")),
        ("sandbox", json!({"backend":"seatbelt", "writePaths":["."]})),
        ("agentToolPolicy", json!({"preset":"none"})),
        ("toolPolicy", json!({})),
        ("command", json!("rm -rf .")),
    ] {
        let mut definition = json!({"defaults":{}, "nodes":[{"kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}]});
        definition["defaults"][key] = value;
        let caps = derive_caps(&definition);
        assert!(
            caps.writes_workspace && caps.runs_mutating_command && caps.mutating_plugin,
            "{key}"
        );
    }
}

struct TaggedCatalog;
impl WorkflowCatalogPort for TaggedCatalog {
    fn list(&self) -> Vec<CatalogEntry> {
        ["z-match", "a-match"]
            .into_iter()
            .map(|id| CatalogEntry {
                workflow_id: id.into(),
                content_sha256: String::new(),
                tags: vec!["research".into()],
                description: String::new(),
            })
            .collect()
    }
    fn load(&self, id: &str) -> Option<(Value, String)> {
        ["hint", "preferred", "z-match", "a-match"]
            .contains(&id)
            .then(|| {
                (
                    json!({"id":id,"nodes":[{"id":"one","kind":"agent"}]}),
                    String::new(),
                )
            })
    }
}

#[test]
fn explicit_hint_precedes_preferred_workflows() {
    let mut r = request(&TaggedCatalog);
    r.workflow_hint = Some("hint".into());
    assert_eq!(resolve(r).unwrap().definition["id"], "hint");
}

#[test]
fn catalog_tag_match_is_sorted_before_archetype() {
    let mut r = request(&TaggedCatalog);
    r.topic.preferred_workflows.clear();
    r.topic.delegatable_tags.push("research".into());
    assert_eq!(resolve(r).unwrap().definition["id"], "a-match");
}

#[test]
fn explicit_missing_hint_is_an_error() {
    let mut first = request(&TaggedCatalog);
    first.workflow_hint = Some("missing".into());
    assert!(resolve(first).unwrap_err().contains("missing"));
    let mut request = request(&TaggedCatalog);
    request.route.as_mut().unwrap().workflow_hint = Some("missing".into());
    assert!(resolve(request).is_err());
}

#[test]
fn plugin_name_inference_is_advisory_for_wrapped_commands() {
    let wrapped = json!({"nodes":[{"kind":"command", "command":"sh -c noko-mail-sender", "sandbox":{"backend":"seatbelt", "networkPolicy":"denied"}}]});
    let caps = derive_caps(&wrapped);
    // A wrapper hides the plugin name: sandbox enforcement remains the boundary.
    assert!(!caps.mutating_plugin);
}
