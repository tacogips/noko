use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex},
};

use async_graphql::{Request, Variables, async_trait::async_trait};
use async_graphql_parser::{
    parse_query, parse_schema,
    types::{TypeKind, TypeSystemDefinition},
};
use noko_graphql::{
    Domain, GraphqlError, GraphqlSchema, HostSurfaceProfile, RootKind, Scope,
    registry::{
        ConsolidateWorkflowsInput, DeleteMutableWorkflowInput, RegisterWorkflow, RegistryPrincipal,
        RegistrySource, SetWorkflowActivationInput, UpdateWorkflow, WorkflowActivationState,
        WorkflowBundleReferenceKind, WorkflowFilter, WorkflowMutationPayload, WorkflowProvenance,
        WorkflowRegistryEntry, WorkflowRegistryErrorCode, WorkflowRegistryProvider,
        WorkflowRegistryScope, WorkflowRegistrySourceKind, WorkflowTargetInput,
    },
};
use serde_json::{Value, json};

#[derive(Default)]
struct Fixture(Mutex<Vec<Event>>);

#[derive(Debug, PartialEq)]
enum Event {
    List(WorkflowFilter, String),
    Get(String),
    RegisterDefinition(Value, Option<bool>),
    RegisterBundle(WorkflowBundleReferenceKind, String),
    Update(String, String, Value),
    UpdateBundle(String, String),
    Delete(String, Option<String>),
    Activate(
        WorkflowActivationState,
        Option<WorkflowActivationState>,
        Option<String>,
    ),
    Consolidate(Vec<String>, String),
}

fn entry(id: String) -> WorkflowRegistryEntry {
    WorkflowRegistryEntry {
        origin_id: "fixture-origin".into(),
        workflow_id: id,
        name: "Fixture workflow".into(),
        description: None,
        scope: WorkflowRegistryScope::User,
        source_kind: WorkflowRegistrySourceKind::Workflow,
        provenance: WorkflowProvenance::Mutable,
        mutable: true,
        activation_state: WorkflowActivationState::Active,
        valid: true,
        package_name: None,
        package_version: None,
        definition: None,
        definition_revision: Some("fixture-revision".into()),
        diagnostics: vec![],
    }
}

fn accepted() -> WorkflowMutationPayload {
    WorkflowMutationPayload {
        accepted: true,
        overwritten: false,
        workflow: Some(entry("fixture".into())),
        retired_workflows: vec![],
        errors: vec![],
    }
}

#[async_trait]
impl WorkflowRegistryProvider for Fixture {
    async fn workflows(
        &self,
        principal: &RegistryPrincipal,
        filter: WorkflowFilter,
    ) -> Result<Vec<WorkflowRegistryEntry>, WorkflowRegistryErrorCode> {
        self.0
            .lock()
            .unwrap()
            .push(Event::List(filter, principal.id.clone()));
        Ok(vec![entry("listed".into())])
    }

    async fn workflow(
        &self,
        _: &RegistryPrincipal,
        target: WorkflowTargetInput,
    ) -> Result<WorkflowRegistryEntry, WorkflowRegistryErrorCode> {
        self.0
            .lock()
            .unwrap()
            .push(Event::Get(target.workflow_id.clone()));
        if target.workflow_id == "missing" {
            return Err(WorkflowRegistryErrorCode::WorkflowNotFound);
        }
        Ok(entry(target.workflow_id))
    }

    async fn register_mutable_workflow(
        &self,
        _: &RegistryPrincipal,
        request: RegisterWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        let event = match request.source {
            RegistrySource::Definition(definition) => Event::RegisterDefinition(
                serde_json::from_slice(definition.as_bytes()).unwrap(),
                request.overwrite,
            ),
            RegistrySource::Bundle(bundle) => Event::RegisterBundle(bundle.kind, bundle.value),
        };
        self.0.lock().unwrap().push(event);
        Ok(accepted())
    }

    async fn update_mutable_workflow(
        &self,
        principal: &RegistryPrincipal,
        request: UpdateWorkflow,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        let event = match request {
            UpdateWorkflow::Definition {
                target,
                expected_revision,
                definition,
            } => {
                assert!(principal.authoring);
                let event = Event::Update(
                    target.workflow_id,
                    expected_revision.clone(),
                    serde_json::from_slice(definition.as_bytes()).unwrap(),
                );
                self.0.lock().unwrap().push(event);
                if expected_revision == "fixture-revision" {
                    return Ok(accepted());
                }
                return Err(WorkflowRegistryErrorCode::RegistryConflict);
            }
            UpdateWorkflow::Bundle { target, bundle } => {
                Event::UpdateBundle(target.workflow_id, bundle.value)
            }
        };
        self.0.lock().unwrap().push(event);
        Ok(accepted())
    }

    async fn delete_mutable_workflow(
        &self,
        _: &RegistryPrincipal,
        input: DeleteMutableWorkflowInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        self.0.lock().unwrap().push(Event::Delete(
            input.target.workflow_id,
            input.expected_definition_revision,
        ));
        Ok(accepted())
    }

    async fn set_workflow_activation(
        &self,
        _: &RegistryPrincipal,
        input: SetWorkflowActivationInput,
        state: WorkflowActivationState,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        self.0.lock().unwrap().push(Event::Activate(
            state,
            input.expected_activation_state,
            input.expected_definition_revision,
        ));
        Ok(accepted())
    }

    async fn consolidate_workflows(
        &self,
        _: &RegistryPrincipal,
        input: ConsolidateWorkflowsInput,
    ) -> Result<WorkflowMutationPayload, WorkflowRegistryErrorCode> {
        self.0.lock().unwrap().push(Event::Consolidate(
            input
                .sources
                .into_iter()
                .map(|target| target.workflow_id)
                .collect(),
            input.replacement.value,
        ));
        Ok(accepted())
    }
}

fn setup() -> (GraphqlSchema, Arc<Fixture>) {
    let fixture = Arc::new(Fixture::default());
    (
        GraphqlSchema::new(HostSurfaceProfile::ServeMachine, fixture.clone()),
        fixture,
    )
}

fn principal(local: bool) -> RegistryPrincipal {
    RegistryPrincipal {
        id: "author-fixture".into(),
        locally_trusted: local,
        authoring: true,
    }
}

async fn execute(
    schema: &GraphqlSchema,
    request: impl Into<Request>,
    scope: Scope,
    local: bool,
) -> Value {
    let response = schema
        .execute(1024, request.into(), scope, principal(local))
        .await
        .unwrap();
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    response.data.into_json().unwrap()
}

#[test]
fn built_sdl_matches_implemented_inventory_on_every_profile() {
    for profile in [
        HostSurfaceProfile::ServeMachine,
        HostSurfaceProfile::ServeBrowser,
        HostSurfaceProfile::CliLibrary,
        HostSurfaceProfile::NokoApp,
    ] {
        let schema = GraphqlSchema::new(profile, Arc::new(Fixture::default()));
        let mut actual = BTreeSet::new();
        for item in parse_schema(schema.sdl()).unwrap().definitions {
            let TypeSystemDefinition::Type(definition) = item else {
                continue;
            };
            let kind = match definition.node.name.node.as_str() {
                "Query" => RootKind::Query,
                "Mutation" => RootKind::Mutation,
                _ => continue,
            };
            let TypeKind::Object(object) = definition.node.kind else {
                panic!("root must be an object")
            };
            for field in object.fields {
                assert!(actual.insert((kind, field.node.name.node.to_string())));
            }
        }
        let expected: BTreeSet<_> = profile
            .roots()
            .filter(|field| field.domain == Domain::WorkflowRegistry)
            .map(|field| (field.kind, field.name.to_owned()))
            .collect();
        assert_eq!(actual, expected);
        assert_eq!(actual.len(), 8);
    }
}

#[tokio::test]
async fn scope_preflight_and_mounted_field_checks_precede_provider_calls() {
    let (schema, fixture) = setup();
    let document = "query Allowed { workflows { workflows { name } } } mutation Denied { deleteMutableWorkflow(input: {target: {workflowId: \"fixture\"}}) { accepted } }";
    for (request, scope) in [
        (Request::new(document).operation_name("Allowed"), Scope::Read),
        (Request::new("query Allowed { workflows { workflows { name } } } mutation Unsupported { runPluginAction }").operation_name("Allowed"), Scope::Admin),
    ] {
        assert!(matches!(
            schema.execute(1024, request, scope, principal(false)).await,
            Err(GraphqlError::ScopeInsufficient)
        ));
    }
    assert!(fixture.0.lock().unwrap().is_empty());

    let mut forged_cache = Request::new("{ workflows { workflows { workflowId } } }");
    forged_cache.set_parsed_query(parse_query("mutation { deleteMutableWorkflow(input:{target:{workflowId:\"fixture\"}}) { accepted } }").unwrap());
    let result = execute(&schema, forged_cache, Scope::Read, false).await;
    assert_eq!(result["workflows"]["workflows"][0]["workflowId"], "listed");
    assert_eq!(
        *fixture.0.lock().unwrap(),
        [Event::List(
            WorkflowFilter::default(),
            "author-fixture".into()
        )]
    );
}

#[tokio::test]
async fn registry_queries_dispatch_typed_inputs_and_domain_failures() {
    let (schema, fixture) = setup();
    let result = execute(&schema, "{ workflows(filter: {query: \"query-fixture\", scope: USER}) { workflows { workflowId } errors { code } } workflow(target: {workflowId: \"missing\"}) { workflow { name } errors { code message } } }", Scope::Read, false).await;
    assert_eq!(result["workflows"]["workflows"][0]["workflowId"], "listed");
    assert!(result["workflow"]["workflow"].is_null());
    assert_eq!(
        result["workflow"]["errors"][0]["code"],
        "WORKFLOW_NOT_FOUND"
    );
    let events = fixture.0.lock().unwrap();
    assert!(events.contains(&Event::Get("missing".into())));
    assert!(events.iter().any(|event| matches!(event, Event::List(filter, id) if filter.query.as_deref() == Some("query-fixture") && id == "author-fixture")));
}

#[tokio::test]
async fn valid_mutations_dispatch_each_domain_action_and_preserve_expected_revisions() {
    let (schema, fixture) = setup();
    let document = r#"
      mutation Registry($definition: JSONObject!) {
        registerMutableWorkflow(input: {definition: $definition, overwrite: true}) { accepted }
        updateMutableWorkflow(input: {target: {workflowId: "fixture"}, definition: $definition, expectedDefinitionRevision: "fixture-revision"}) { accepted }
        deleteMutableWorkflow(input: {target: {workflowId:"fixture"}, expectedDefinitionRevision: "fixture-revision"}) { accepted }
        activateWorkflow(input: {target: {workflowId:"fixture"}, expectedDefinitionRevision: "fixture-revision", expectedActivationState: DEACTIVATED}) { accepted }
        deactivateWorkflow(input: {target: {workflowId:"fixture"}, expectedActivationState: ACTIVE}) { accepted }
        consolidateWorkflows(input: {sources:[{workflowId:"fixture"}], replacement:{kind:MANAGED_REFERENCE,value:"managed-fixture"},retireMode:DELETE}) { accepted }
      }
    "#;
    let definition = json!({"nodes":[{"id":"node","prompt":{"$rielaRetain":"opaque-fixture"}}]});
    let variables = Variables::from_json(json!({"definition":definition}));
    let result = execute(
        &schema,
        Request::new(document).variables(variables),
        Scope::Operate,
        false,
    )
    .await;
    assert!(
        result
            .as_object()
            .unwrap()
            .values()
            .all(|payload| payload["accepted"] == true)
    );
    assert_eq!(
        *fixture.0.lock().unwrap(),
        [
            Event::RegisterDefinition(definition.clone(), Some(true)),
            Event::Update("fixture".into(), "fixture-revision".into(), definition),
            Event::Delete("fixture".into(), Some("fixture-revision".into())),
            Event::Activate(
                WorkflowActivationState::Active,
                Some(WorkflowActivationState::Deactivated),
                Some("fixture-revision".into())
            ),
            Event::Activate(
                WorkflowActivationState::Deactivated,
                Some(WorkflowActivationState::Active),
                None
            ),
            Event::Consolidate(vec!["fixture".into()], "managed-fixture".into()),
        ]
    );
    let stale = execute(&schema, r#"mutation { updateMutableWorkflow(input:{target:{workflowId:"fixture"},definition:{nodes:[]},expectedDefinitionRevision:"stale"}) { accepted errors { code } } }"#, Scope::Operate, false).await;
    assert_eq!(stale["updateMutableWorkflow"]["accepted"], false);
    assert_eq!(
        stale["updateMutableWorkflow"]["errors"][0]["code"],
        "REGISTRY_CONFLICT"
    );
}

#[tokio::test]
async fn definition_admission_and_remote_bundle_guard_block_provider_side_effects() {
    let (schema, fixture) = setup();
    let invalid = r#"mutation {
      missing: registerMutableWorkflow(input:{}) {accepted errors {code}}
      both: registerMutableWorkflow(input:{definition:{},bundle:{kind:MANAGED_REFERENCE,value:"valid"}}) {accepted errors {code}}
      update: updateMutableWorkflow(input:{target:{workflowId:"fixture"},definition:{nodes:[]}}) {accepted errors {code}}
      revision: updateMutableWorkflow(input:{target:{workflowId:"fixture"},bundle:{kind:MANAGED_REFERENCE,value:"valid"},expectedDefinitionRevision:"unexpected"}) {accepted errors {code}}
      local: registerMutableWorkflow(input:{bundle:{kind:LOCAL_PATH,value:"fixture-bundle"}}) {accepted errors {code}}
    }"#;
    let result = execute(&schema, invalid, Scope::Operate, false).await;
    for name in ["missing", "both", "update", "revision"] {
        assert_eq!(result[name]["accepted"], false);
        assert_eq!(result[name]["errors"][0]["code"], "INVALID_WORKFLOW");
    }
    assert_eq!(
        result["local"]["errors"][0]["code"],
        "UNSUPPORTED_BUNDLE_REFERENCE"
    );

    let mut too_deep = json!(0);
    for _ in 0..10 {
        too_deep = json!({"child":too_deep});
    }
    let malformed =
        Request::new("mutation { registerMutableWorkflow(input:{definition:[0]}) {accepted} }");
    let malformed = schema
        .execute(512, malformed, Scope::Operate, principal(false))
        .await
        .unwrap();
    assert!(!malformed.errors.is_empty());
    for definition in [too_deep, json!({"text": "d".repeat(512 * 1024)})] {
        let request = Request::new("mutation($input:RegisterMutableWorkflowInput!) { registerMutableWorkflow(input:$input) { accepted errors { code } } }")
            .variables(Variables::from_json(json!({"input":{"definition":definition}})));
        let result = execute(&schema, request, Scope::Operate, false).await;
        assert_eq!(
            result["registerMutableWorkflow"]["errors"][0]["code"],
            "INVALID_WORKFLOW"
        );
    }
    assert!(fixture.0.lock().unwrap().is_empty());

    let result = execute(&schema, r#"mutation { registerMutableWorkflow(input:{bundle:{kind:LOCAL_PATH,value:"fixture-bundle"}}) {accepted} }"#, Scope::Operate, true).await;
    assert_eq!(result["registerMutableWorkflow"]["accepted"], true);
    assert_eq!(
        *fixture.0.lock().unwrap(),
        [Event::RegisterBundle(
            WorkflowBundleReferenceKind::LocalPath,
            "fixture-bundle".into()
        )]
    );
}
