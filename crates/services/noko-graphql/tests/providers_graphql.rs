use async_graphql::{EmptySubscription, Request, Schema, async_trait::async_trait};
use noko_graphql::{Scope, ask::BotOrigin, bots::BotPrincipal, providers::*};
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
    async fn pairing_grants(
        &self,
        principal: &BotPrincipal,
    ) -> Result<PairingGrantListPayload, ProviderError> {
        self.calls
            .lock()
            .unwrap()
            .push(format!("pairing_grants:{}", principal.id));
        Ok(PairingGrantListPayload { grants: vec![] })
    }
    async fn remotes(&self, principal: &BotPrincipal) -> Result<RemoteListPayload, ProviderError> {
        self.calls
            .lock()
            .unwrap()
            .push(format!("remotes:{}", principal.id));
        Ok(RemoteListPayload {
            active: "local".into(),
            remotes: vec![],
        })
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
    async fn mint_pairing_code(
        &self,
        principal: &BotPrincipal,
        input: MintPairingCodeInput,
    ) -> Result<PairingCodePayload, ProviderError> {
        assert_eq!(input.address, "local");
        self.calls
            .lock()
            .unwrap()
            .push(format!("mint_pairing_code:{}", principal.id));
        Ok(PairingCodePayload {
            code: "one-time".into(),
            expires_at: "later".into(),
            address: "local".into(),
            scope: "read".into(),
        })
    }
    async fn revoke_pairing_grant(
        &self,
        principal: &BotPrincipal,
        input: RevokePairingGrantInput,
    ) -> Result<PairingGrantListPayload, ProviderError> {
        assert_eq!(input.grant_id, "g");
        self.calls
            .lock()
            .unwrap()
            .push(format!("revoke_pairing_grant:{}", principal.id));
        Ok(PairingGrantListPayload { grants: vec![] })
    }
    async fn add_remote(
        &self,
        principal: &BotPrincipal,
        input: AddRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError> {
        assert_eq!((&*input.name, &*input.code), ("n", "c"));
        self.calls
            .lock()
            .unwrap()
            .push(format!("add_remote:{}", principal.id));
        Ok(RemoteListPayload {
            active: "local".into(),
            remotes: vec![],
        })
    }
    async fn remove_remote(
        &self,
        principal: &BotPrincipal,
        input: RemoveRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError> {
        assert_eq!(input.name, "n");
        self.calls
            .lock()
            .unwrap()
            .push(format!("remove_remote:{}", principal.id));
        Ok(RemoteListPayload {
            active: "local".into(),
            remotes: vec![],
        })
    }
    async fn use_remote(
        &self,
        principal: &BotPrincipal,
        input: UseRemoteInput,
    ) -> Result<RemoteListPayload, ProviderError> {
        assert_eq!(input.name, "n");
        self.calls
            .lock()
            .unwrap()
            .push(format!("use_remote:{}", principal.id));
        Ok(RemoteListPayload {
            active: "local".into(),
            remotes: vec![],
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
        ("{ pairingGrants { grants { grantId } } }", Scope::Admin),
        ("{ remotes { active } }", Scope::Admin),
        (
            "mutation { refreshProviders(input: {}) { providers { instanceId } } }",
            Scope::Operate,
        ),
        (
            "mutation { removeProviderInstance(input: {instanceId: \"x\"}) { providers { instanceId } } }",
            Scope::Admin,
        ),
        (
            "mutation { mintPairingCode(input: {address: \"local\"}) { code } }",
            Scope::Admin,
        ),
        (
            "mutation { revokePairingGrant(input: {grantId: \"g\"}) { grants { grantId } } }",
            Scope::Admin,
        ),
        (
            "mutation { addRemote(input: {name: \"n\", code: \"c\"}) { active } }",
            Scope::Admin,
        ),
        (
            "mutation { removeRemote(input: {name: \"n\"}) { active } }",
            Scope::Admin,
        ),
        (
            "mutation { useRemote(input: {name: \"n\"}) { active } }",
            Scope::Admin,
        ),
    ];
    let sdl = schema.sdl();
    for signature in [
        "modelCatalog(providerInstanceId: String, remote: String): ModelCatalogPayload!",
        "providers(remote: String): ProviderListPayload!",
        "provider(instanceId: String!, remote: String): ProviderPayload!",
        "pairingGrants: PairingGrantListPayload!",
        "remotes: RemoteListPayload!",
        "refreshProviders(input: RefreshProvidersInput!): ProviderListPayload!",
        "saveProviderInstance(input: SaveProviderInstanceInput!): ProviderPayload!",
        "removeProviderInstance(input: RemoveProviderInstanceInput!): ProviderListPayload!",
        "mintPairingCode(input: MintPairingCodeInput!): PairingCodePayload!",
        "revokePairingGrant(input: RevokePairingGrantInput!): PairingGrantListPayload!",
        "addRemote(input: AddRemoteInput!): RemoteListPayload!",
        "removeRemote(input: RemoveRemoteInput!): RemoteListPayload!",
        "useRemote(input: UseRemoteInput!): RemoteListPayload!",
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
    for query in [
        "{ pairingGrants { grants { grantId } } }",
        "{ remotes { active } }",
    ] {
        let result = schema.execute(request(query, Scope::Read)).await;
        assert_eq!(result.errors[0].message, "scope_insufficient");
    }
    let result = schema
        .execute(request(
            "mutation { refreshProviders(input: {}) { providers { instanceId } } }",
            Scope::Read,
        ))
        .await;
    assert_eq!(result.errors[0].message, "scope_insufficient");
    let result = schema.execute(Request::new("{ remotes { active } }")).await;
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
