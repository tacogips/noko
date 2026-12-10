use http::{Method, header::AUTHORIZATION};
use noko_plugin_ganalytics_core::secret::SecretValue;
use noko_plugin_ganalytics_read::account::account_request;

#[test]
fn account_lookup_uses_validated_name_and_sensitive_token() {
    let token = SecretValue::new("secret-token".into());
    let request = account_request("accounts/123", &token).unwrap();
    assert_eq!(request.method(), Method::GET);
    assert_eq!(
        request.uri(),
        "https://analyticsadmin.googleapis.com/v1beta/accounts/123"
    );
    assert!(request.headers()[AUTHORIZATION].is_sensitive());
    assert!(account_request("accounts/../token", &token).is_err());
    assert!(account_request("accounts/123?key=bad", &token).is_err());
}

#[tokio::test]
async fn account_lookup_honors_pre_cancellation() {
    let cancel = tokio_util::sync::CancellationToken::new();
    cancel.cancel();
    let token = SecretValue::new("secret-token".into());
    assert!(
        noko_plugin_ganalytics_read::account::account_lookup("accounts/123", &token, &cancel)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn account_catalog_preflight_and_resolver_are_connected() {
    use noko_plugin_ganalytics_core::{preflight::prepare, tiers::Tier};
    use noko_plugin_ganalytics_read::{account::AccountResolver, catalog::account_catalog};
    use noko_tool_kit::graphql::Resolver;
    let catalog = account_catalog();
    assert!(catalog.validate().is_empty());
    assert!(
        prepare(
            "{ gaAccount(name: \"accounts/123\") { name displayName } }",
            serde_json::Map::new(),
            &catalog,
            Tier::Reader
        )
        .is_ok()
    );
    let cancel = tokio_util::sync::CancellationToken::new();
    cancel.cancel();
    let resolver = AccountResolver {
        token: SecretValue::new("token".into()),
        cancel,
    };
    let mut arguments = serde_json::Map::new();
    arguments.insert("name".into(), "accounts/123".into());
    assert!(resolver.resolve(arguments).await.is_err());
}

#[test]
fn data_sharing_query_is_in_the_reader_catalog() {
    use noko_plugin_ganalytics_core::{preflight::prepare, tiers::Tier};
    use noko_plugin_ganalytics_read::catalog::account_catalog;
    let catalog = account_catalog();
    assert!(catalog.validate().is_empty());
    assert!(prepare("{ gaDataSharingSettings(name: \"accounts/123/dataSharingSettings\") { name sharingWithOthersEnabled } }", serde_json::Map::new(), &catalog, Tier::Reader).is_ok());
}

#[test]
fn reader_catalog_supports_account_connection_and_typed_page_variables() {
    use noko_plugin_ganalytics_core::{preflight::prepare, tiers::Tier};
    use noko_plugin_ganalytics_read::catalog::reader_catalog;
    let catalog = reader_catalog();
    assert!(catalog.validate().is_empty());
    let variables = serde_json::json!({"page": {"pageSize": 10, "nextPageToken": "cursor"}});
    assert!(prepare("query Accounts($page: PageInput) { gaAccounts(page: $page) { nodes { name displayName } pageInfo { nextPageToken } } }", variables.as_object().unwrap().clone(), &catalog, Tier::Reader).is_ok());
}
