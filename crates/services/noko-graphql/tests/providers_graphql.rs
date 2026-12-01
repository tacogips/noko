use async_graphql::{EmptySubscription, Request, Schema, async_trait::async_trait};
use noko_graphql::{Scope, providers::*};
use std::sync::{Arc, Mutex};
#[derive(Default)]
struct Mock {
    calls: Mutex<Vec<String>>,
}
fn sample() -> ProviderPayload {
    let origin = BotOrigin {
        remote: "trusted-remote".into(),
        server_id: None,
        server_name: None,
        verified: true,
        connection: "connected".into(),
        observed_at: "now".into(),
    };
    ProviderPayload {
        origin: Some(origin.clone()),
        provider: ProviderInstance {
            instance_id: "instance".into(),
            driver: "driver".into(),
            label: None,
            account: None,
            built_in: false,
            availability: None,
            authentication: None,
            version: None,
            failures: vec![],
            probed_at: None,
            models: vec![],
            origin,
        },
    }
}
#[async_trait]
impl ProvidersProvider for Mock {
    async fn model_catalog(
        &self,
        principal: &BotPrincipal,
        provider_instance_id: Option<String>,
        remote: Option<String>,
    ) -> Result<ModelCatalogPayload, ProviderError> {
        assert!(provider_instance_id.is_none() && remote.is_none());
        self.calls
            .lock()
            .unwrap()
            .push(format!("model_catalog:{}", principal.id));
        Ok(ModelCatalogPayload {
            providers: vec![],
            origin: None,
        })
    }
    async fn providers(
        &self,
        principal: &BotPrincipal,
        remote: Option<String>,
    ) -> Result<ProviderListPayload, ProviderError> {
        assert!(remote.is_none());
        self.calls
            .lock()
            .unwrap()
            .push(format!("providers:{}", principal.id));
        Ok(ProviderListPayload {
            providers: vec![],
            origin: None,
        })
    }
    async fn provider(
        &self,
        principal: &BotPrincipal,
        instance_id: String,
        remote: Option<String>,
    ) -> Result<ProviderPayload, ProviderError> {
        assert!(remote.is_none());
        self.calls
            .lock()
            .unwrap()
            .push(format!("provider:{}", principal.id));
        if instance_id == "secret" {
            Err(ProviderError)
        } else {
            Ok(sample())
        }
    }
    async fn refresh_providers(
        &self,
        principal: &BotPrincipal,
        input: RefreshProvidersInput,
    ) -> Result<ProviderListPayload, ProviderError> {
        assert!(input.instance_id.is_none() && input.remote.is_none());
        self.calls
            .lock()
            .unwrap()
            .push(format!("refresh_providers:{}", principal.id));
        Ok(ProviderListPayload {
            providers: vec![],
            origin: None,
        })
    }
    async fn save_provider_instance(
        &self,
        principal: &BotPrincipal,
        input: SaveProviderInstanceInput,
    ) -> Result<ProviderPayload, ProviderError> {
        assert_eq!(input.instance_id, "x");
        self.calls
            .lock()
            .unwrap()
            .push(format!("save_provider_instance:{}", principal.id));
        Ok(sample())
    }
    async fn remove_provider_instance(
        &self,
        principal: &BotPrincipal,
        input: RemoveProviderInstanceInput,
    ) -> Result<ProviderListPayload, ProviderError> {
        assert_eq!(input.instance_id, "x");
        self.calls
            .lock()
            .unwrap()
            .push(format!("remove_provider_instance:{}", principal.id));
        Ok(ProviderListPayload {
            providers: vec![],
            origin: None,
        })
    }
}
fn request(query: &str, scope: Scope) -> Request {
    Request::new(query).data(BotPrincipal {
        id: "trusted".into(),
        locally_trusted: true,
        scope,
    })
}
#[tokio::test]
async fn operations_enforce_scope_and_forward_trusted_principal() {
    let mock = Arc::new(Mock::default());
    let schema = Schema::build(
        ProvidersQuery(mock.clone()),
        ProvidersMutation(mock.clone()),
        EmptySubscription,
    )
    .finish();
    let queries = [
        (
            "{ provider(instanceId: \"x\") { provider { instanceId origin { remote } } origin { remote } } }",
            Scope::Read,
        ),
        (
            "mutation { saveProviderInstance(input: {instanceId: \"x\"}) { provider { instanceId } origin { remote } } }",
            Scope::Admin,
        ),
        (
            "{ modelCatalog { providers { instanceId } origin { remote } } }",
            Scope::Read,
        ),
        ("{ providers { providers { instanceId } } }", Scope::Read),
        (
            "mutation { refreshProviders(input: {}) { providers { instanceId } } }",
            Scope::Operate,
        ),
        (
            "mutation { removeProviderInstance(input: {instanceId: \"x\"}) { providers { instanceId } } }",
            Scope::Admin,
        ),
    ];
    let sdl = schema.sdl();
    for signature in [
        "modelCatalog(providerInstanceId: String): ModelCatalogPayload!",
        "providers: ProviderListPayload!",
        "provider(instanceId: String!): ProviderPayload!",
        "refreshProviders(input: RefreshProvidersInput!): ProviderListPayload!",
        "saveProviderInstance(input: SaveProviderInstanceInput!): ProviderPayload!",
        "removeProviderInstance(input: RemoveProviderInstanceInput!): ProviderListPayload!",
    ] {
        assert!(sdl.contains(signature), "missing SDL {signature}");
    }
    for (query, required) in queries {
        if required != Scope::Read {
            let before = mock.calls.lock().unwrap().len();
            let response = schema.execute(request(query, Scope::Read)).await;
            assert_eq!(response.errors[0].message, "scope_insufficient");
            assert_eq!(mock.calls.lock().unwrap().len(), before);
        }
        if required == Scope::Admin {
            let before = mock.calls.lock().unwrap().len();
            let response = schema.execute(request(query, Scope::Operate)).await;
            assert_eq!(response.errors[0].message, "scope_insufficient");
            assert_eq!(mock.calls.lock().unwrap().len(), before);
        }
    }
    let projected = schema.execute(request("{ provider(instanceId: \"x\") { origin { remote verified } provider { origin { remote } } } }", Scope::Read)).await;
    assert!(projected.errors.is_empty());
    assert!(projected.data.to_string().contains("trusted-remote"));
    mock.calls.lock().unwrap().clear();
    for (query, scope) in queries {
        let result = schema.execute(request(query, scope)).await;
        assert!(result.errors.is_empty(), "{:?}", result.errors);
    }
    assert_eq!(mock.calls.lock().unwrap().len(), queries.len());
    assert!(
        mock.calls
            .lock()
            .unwrap()
            .iter()
            .all(|call| call.ends_with(":trusted"))
    );
    let result = schema
        .execute(request(
            "mutation { refreshProviders(input: {}) { providers { instanceId } } }",
            Scope::Read,
        ))
        .await;
    assert_eq!(result.errors[0].message, "scope_insufficient");
    let result = schema
        .execute(Request::new("{ providers { providers { instanceId } } }"))
        .await;
    assert_eq!(result.errors[0].message, "unauthenticated");
    let result = schema
        .execute(request(
            "{ provider(instanceId: \"secret\") { provider { instanceId } } }",
            Scope::Read,
        ))
        .await;
    assert_eq!(result.errors[0].message, "provider operation failed");
    let result = schema.execute(request("mutation { saveProviderInstance(input: {instanceId: \"x\"}) { provider { instanceId } } }", Scope::Operate)).await;
    assert_eq!(result.errors[0].message, "scope_insufficient");
}
