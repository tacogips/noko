use noko_plugin_ganalytics_core::{resources::matches_resource_pattern, service::ApiService};
use url::Url;

#[test]
fn resource_names_reject_traversal_and_invalid_segments() {
    let patterns = ["accounts/{account}/containers/{container}"];
    assert!(matches_resource_pattern(
        "accounts/123/containers/abc",
        &patterns
    ));
    assert!(!matches_resource_pattern(
        "accounts/../containers/abc",
        &patterns
    ));
    assert!(!matches_resource_pattern(
        "accounts/123/containers/a%2Fb",
        &patterns
    ));
    assert!(!matches_resource_pattern(
        &format!("accounts/{}/containers/x", "a".repeat(129)),
        &patterns
    ));
}

#[test]
fn redirects_are_https_same_service_get_only() {
    let service = ApiService::AnalyticsDataV1Beta;
    let source = Url::parse("https://analyticsdata.googleapis.com/v1beta/x").unwrap();
    let same = Url::parse("https://analyticsdata.googleapis.com/v1beta/y").unwrap();
    let oauth = Url::parse("https://oauth2.googleapis.com/token").unwrap();
    let clear = Url::parse("http://analyticsdata.googleapis.com/v1beta/y").unwrap();
    assert!(service.permits_redirect(true, &source, &same));
    assert!(!service.permits_redirect(false, &source, &same));
    assert!(!service.permits_redirect(true, &source, &oauth));
    assert!(!service.permits_redirect(true, &source, &clear));
}

#[test]
fn secret_formatting_and_scope_requirements_are_safe() {
    use noko_plugin_ganalytics_core::{scopes::ScopeRequirement, secret::SecretValue};
    let secret = SecretValue::new("private-token".into());
    assert!(!format!("{secret} {secret:?}").contains("private-token"));
    assert!(
        !serde_json::to_string(&secret)
            .unwrap()
            .contains("private-token")
    );
    let read = ScopeRequirement::AnalyticsReadonly;
    assert!(read.is_satisfied(&["https://www.googleapis.com/auth/analytics.edit".into()]));
    assert!(!read.is_satisfied(&["https://www.googleapis.com/auth/tagmanager.readonly".into()]));
}

#[test]
fn empty_scope_metadata_denies_access() {
    use noko_plugin_ganalytics_core::scopes::ScopeRequirement;
    assert!(!ScopeRequirement::AnalyticsReadonly.is_satisfied(&[]));
    assert!(!ScopeRequirement::AnalyticsEdit.is_satisfied(&[]));
}
