#![cfg(unix)]
use async_graphql::{Request, Variables};
use noko_graphql::{
    GraphqlSchema, HostSurfaceProfile, Scope,
    registry::{
        HostResolvedWorkflowBundle, HostWorkflowRegistryProvider, RegistryPrincipal,
        WorkflowBundleReferenceInput, WorkflowBundleResolver, WorkflowRegistryErrorCode,
    },
};
use noko_redact::Redactor;
use noko_registry::{catalog::Catalog, mutable::MutableRegistry, service::RegistryService};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};

struct Fixture {
    root: PathBuf,
    schema: GraphqlSchema,
}
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!(
            "noko-graphql-test-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let registry = root.join("temporary-workflows");
        let state = registry.join(".registry-state");
        for dir in [
            state.join("locks"),
            state.join("transactions"),
            root.join("project"),
            root.join("history"),
        ] {
            fs::create_dir_all(dir).unwrap();
        }
        for dir in [state.clone(), state.join("transactions")] {
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let root = root.canonicalize().unwrap();
        let owner = MutableRegistry::with_history_home(
            root.join("temporary-workflows"),
            root.clone(),
            root.join("history"),
        );
        let service = RegistryService::with_catalog(
            owner.clone(),
            Catalog::new(root.join("project"), root.clone(), owner),
        );
        let provider =
            HostWorkflowRegistryProvider::new(service, b"test-only-key".to_vec(), Redactor::new())
                .unwrap()
                .with_bundle_resolver(Arc::new(Resolver(root.clone())));
        Self {
            root,
            schema: GraphqlSchema::new(HostSurfaceProfile::ServeMachine, Arc::new(provider)),
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}
struct Resolver(PathBuf);
impl WorkflowBundleResolver for Resolver {
    fn resolve(
        &self,
        _: &RegistryPrincipal,
        reference: &WorkflowBundleReferenceInput,
    ) -> Result<HostResolvedWorkflowBundle, WorkflowRegistryErrorCode> {
        if !["first", "second", "replacement"].contains(&reference.value.as_str()) {
            return Err(WorkflowRegistryErrorCode::UnsupportedBundleReference);
        }
        Ok(HostResolvedWorkflowBundle {
            workflow_id: reference.value.clone(),
            directory: self.0.join("bundles").join(&reference.value),
            expected_revision: None,
        })
    }
}
fn principal(authoring: bool) -> RegistryPrincipal {
    RegistryPrincipal {
        id: "fixture-author".into(),
        locally_trusted: false,
        authoring,
    }
}
async fn execute(
    f: &Fixture,
    document: &str,
    variables: Value,
    scope: Scope,
    authoring: bool,
) -> Value {
    let request = Request::new(document).variables(Variables::from_json(variables));
    let result = f
        .schema
        .execute(1024, request, scope, principal(authoring))
        .await
        .unwrap();
    assert!(result.errors.is_empty(), "{:?}", result.errors);
    result.data.into_json().unwrap()
}
#[tokio::test]
async fn real_registry_round_trip_preserves_retain_and_enforces_authority() {
    let f = Fixture::new();
    let definition =
        json!({"id":"sample", "nodes":[{"id":"run","kind":"agent","prompt":"synthetic secret"}]});
    let register = "mutation($d:JSONObject!){registerMutableWorkflow(input:{definition:$d}){accepted workflow{originId definitionRevision definition} errors{code}}}";
    let denied = execute(&f, register, json!({"d":definition}), Scope::Operate, false).await;
    assert_eq!(
        denied["registerMutableWorkflow"]["errors"][0]["code"],
        "FORBIDDEN"
    );
    assert!(!f.root.join("temporary-workflows/sample").exists());
    assert!(
        f.schema
            .execute(
                1024,
                Request::new(register).variables(Variables::from_json(json!({"d":definition}))),
                Scope::Read,
                principal(true)
            )
            .await
            .is_err()
    );
    let created = execute(&f, register, json!({"d":definition}), Scope::Operate, true).await;
    let result = &created["registerMutableWorkflow"];
    assert_eq!(
        result["accepted"],
        true,
        "{created}; disk exists: {}",
        f.root.join("temporary-workflows/sample").exists()
    );
    let origin = result["workflow"]["originId"].as_str().unwrap();
    let rev = result["workflow"]["definitionRevision"].as_str().unwrap();
    let mut projected = result["workflow"]["definition"].clone();
    assert!(projected["nodes"][0]["prompt"]["$nokoRetain"].is_string());
    projected["description"] = json!("updated");
    let update = "mutation($origin:String!,$revision:String!,$d:JSONObject!){updateMutableWorkflow(input:{target:{workflowId:\"sample\",scope:USER,originId:$origin},definition:$d,expectedDefinitionRevision:$revision}){accepted workflow{definitionRevision} errors{code}}}";
    let vars = json!({"origin":origin,"revision":rev,"d":projected});
    let updated = execute(&f, update, vars.clone(), Scope::Operate, true).await;
    assert_eq!(
        updated["updateMutableWorkflow"]["accepted"], true,
        "{updated}"
    );
    let stale = execute(&f, update, vars, Scope::Operate, true).await;
    assert_eq!(
        stale["updateMutableWorkflow"]["errors"][0]["code"],
        "REGISTRY_CONFLICT"
    );
    let stored: Value = serde_json::from_slice(
        &fs::read(f.root.join("temporary-workflows/sample/workflow.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(stored["nodes"][0]["prompt"], "synthetic secret");
    let revision = updated["updateMutableWorkflow"]["workflow"]["definitionRevision"]
        .as_str()
        .unwrap();
    let deactivate = "mutation($origin:String!,$revision:String!){deactivateWorkflow(input:{target:{workflowId:\"sample\",scope:USER,originId:$origin},expectedDefinitionRevision:$revision,expectedActivationState:ACTIVE}){accepted errors{code}}}";
    let vars = json!({"origin":origin,"revision":revision});
    let changed = execute(&f, deactivate, vars.clone(), Scope::Operate, true).await;
    assert_eq!(changed["deactivateWorkflow"]["accepted"], true, "{changed}");
    let delete = "mutation($origin:String!,$revision:String!){deleteMutableWorkflow(input:{target:{workflowId:\"sample\",scope:USER,originId:$origin},expectedDefinitionRevision:$revision}){accepted errors{code}}}";
    let deleted = execute(&f, delete, vars, Scope::Operate, true).await;
    assert_eq!(
        deleted["deleteMutableWorkflow"]["accepted"], true,
        "{deleted}"
    );
}

#[tokio::test]
async fn host_bundle_capability_requires_local_authority_and_consolidates_exact_origins() {
    let f = Fixture::new();
    for id in ["first", "second", "replacement"] {
        let dir = f.root.join("bundles").join(id);
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("workflow.json"),
            serde_json::to_vec(&json!({"id":id,"nodes":[{"id":"run","kind":"agent"}]})).unwrap(),
        )
        .unwrap();
    }
    let register = "mutation($ref:String!){registerMutableWorkflow(input:{bundle:{kind:MANAGED_REFERENCE,value:$ref}}){accepted workflow{originId} errors{code}}}";
    let denied = execute(&f, register, json!({"ref":"first"}), Scope::Operate, true).await;
    assert_eq!(
        denied["registerMutableWorkflow"]["errors"][0]["code"],
        "UNSUPPORTED_BUNDLE_REFERENCE"
    );
    let mut origins = Vec::new();
    for id in ["first", "second"] {
        let request = Request::new(register).variables(Variables::from_json(json!({"ref":id})));
        let p = RegistryPrincipal {
            locally_trusted: true,
            ..principal(true)
        };
        let response = f
            .schema
            .execute(1024, request, Scope::Operate, p)
            .await
            .unwrap();
        assert!(response.errors.is_empty());
        let data = response.data.into_json().unwrap();
        assert_eq!(data["registerMutableWorkflow"]["accepted"], true, "{data}");
        origins.push(
            data["registerMutableWorkflow"]["workflow"]["originId"]
                .as_str()
                .unwrap()
                .to_owned(),
        );
    }
    let doc = r#"mutation($a:String!,$b:String!){consolidateWorkflows(input:{sources:[{workflowId:"first",scope:USER,originId:$a},{workflowId:"second",scope:USER,originId:$b}],replacement:{kind:MANAGED_REFERENCE,value:"replacement"},retireMode:DEACTIVATE}){accepted workflow{workflowId} retiredWorkflows{workflowId activationState} errors{code}}}"#;
    let request =
        Request::new(doc).variables(Variables::from_json(json!({"a":origins[0],"b":origins[1]})));
    let p = RegistryPrincipal {
        locally_trusted: true,
        ..principal(true)
    };
    let response = f
        .schema
        .execute(1024, request, Scope::Operate, p)
        .await
        .unwrap();
    assert!(response.errors.is_empty());
    let data = response.data.into_json().unwrap();
    assert_eq!(data["consolidateWorkflows"]["accepted"], true, "{data}");
    assert_eq!(
        data["consolidateWorkflows"]["retiredWorkflows"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        data["consolidateWorkflows"]["workflow"]["workflowId"],
        "replacement"
    );
}
