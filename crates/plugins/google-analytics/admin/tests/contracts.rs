use bytes::Bytes;
use http::Request;
use noko_httpx::{ClientOptions, HttpxClient, RedirectPolicy};
use noko_plugin_ganalytics_admin::{
    admin_mutation_request, admin_mutations, admin_queries, admin_query_request,
};
use noko_plugin_ganalytics_core::{
    secret::SecretValue,
    tiers::{ADMIN_MUTATIONS, ADMIN_QUERIES},
};
use noko_plugin_ganalytics_write::dispatch_mutation;
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn args(values: &[(&str, Value)]) -> Map<String, Value> {
    values
        .iter()
        .map(|(k, v)| ((*k).into(), v.clone()))
        .collect()
}
fn token() -> SecretValue {
    SecretValue::new("synthetic-token".into())
}

#[test]
fn registries_cover_the_admin_tier() {
    assert_eq!(
        admin_mutations()
            .iter()
            .map(|s| s.field)
            .collect::<Vec<_>>(),
        ADMIN_MUTATIONS
    );
    assert_eq!(
        admin_queries().iter().map(|s| s.field).collect::<Vec<_>>(),
        ADMIN_QUERIES
    );
}

#[test]
fn deletes_require_exact_confirmation_before_request() {
    let spec = admin_mutations()
        .iter()
        .find(|s| s.field == "gaDeleteProperty")
        .expect("spec");
    let target = "properties/123";
    assert!(
        admin_mutation_request(
            spec,
            &args(&[
                ("name", json!(target)),
                ("confirm", json!("properties/456"))
            ]),
            &token()
        )
        .is_err()
    );
    let request = admin_mutation_request(
        spec,
        &args(&[("name", json!(target)), ("confirm", json!(target))]),
        &token(),
    )
    .expect("request");
    assert!(
        admin_mutation_request(
            spec,
            &args(&[
                ("name", json!("accounts/123")),
                ("confirm", json!("accounts/123"))
            ]),
            &token(),
        )
        .is_err()
    );
    assert_eq!(request.method(), "DELETE");
    assert_eq!(
        request.uri().to_string(),
        "https://analyticsadmin.googleapis.com/v1alpha/properties/123"
    );
}

#[test]
fn query_paths_and_unsupported_operations_are_fixed() {
    let spec = admin_queries()
        .iter()
        .find(|s| s.field == "gtmUserPermissions")
        .expect("spec");
    let req = admin_query_request(spec, &args(&[("parent", json!("accounts/123"))]), &token())
        .expect("query");
    assert_eq!(
        req.uri().to_string(),
        "https://tagmanager.googleapis.com/tagmanager/v2/accounts/123/user_permissions"
    );
    let unsupported = admin_queries()
        .iter()
        .find(|s| s.field == "gaBatchGetAccountAccessBindings")
        .expect("spec");
    assert!(admin_query_request(unsupported, &Map::new(), &token()).is_err());
}

#[tokio::test]
async fn delete_dispatch_uses_loopback_and_sends_once() {
    let server = MockServer::start().await;
    Mock::given(method("DELETE"))
        .and(path("/v1alpha/properties/123"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"ok": true})))
        .expect(1)
        .mount(&server)
        .await;
    let spec = admin_mutations()
        .iter()
        .find(|s| s.field == "gaDeleteProperty")
        .expect("spec");
    let mut req: Request<Bytes> = admin_mutation_request(
        spec,
        &args(&[
            ("name", json!("properties/123")),
            ("confirm", json!("properties/123")),
        ]),
        &token(),
    )
    .expect("request");
    *req.uri_mut() = format!("{}{}", server.uri(), req.uri().path())
        .parse()
        .expect("mock uri");
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    assert_eq!(
        dispatch_mutation(&client, req, &CancellationToken::new())
            .await
            .expect("response"),
        json!({"ok":true})
    );
}

#[test]
fn query_and_delete_reject_wrong_resource_shapes() {
    for (field, bad) in [
        ("gaAccountAccessBindings", "properties/1"),
        ("gaAccountAccessBindings", "accounts/1/containers/2"),
        ("gaPropertyAccessBinding", "accounts/1"),
        ("gtmUserPermission", "accounts/1/containers/2"),
    ] {
        let spec = admin_queries()
            .iter()
            .find(|s| s.field == field)
            .expect(field);
        assert!(
            admin_query_request(spec, &args(&[(spec.argument, json!(bad))]), &token()).is_err(),
            "{field}"
        );
    }
    for bad in [
        "accounts/1/containers/2/tags/3",
        "accounts/1/containers/2/versions/3/tags/4",
    ] {
        let spec = admin_mutations()
            .iter()
            .find(|s| s.field == "gtmDeleteTag")
            .expect("spec");
        assert!(
            admin_mutation_request(
                spec,
                &args(&[("name", json!(bad)), ("confirm", json!(bad))]),
                &token()
            )
            .is_err()
        );
    }
}

#[test]
fn special_endpoints_use_expected_methods_and_urls() {
    for (field, target, suffix) in [
        (
            "gtmReauthorizeEnvironment",
            "accounts/1/containers/2/environments/3",
            ":reauthorize",
        ),
        (
            "gtmUndeleteVersion",
            "accounts/1/containers/2/versions/3",
            ":undelete",
        ),
    ] {
        let spec = admin_mutations()
            .iter()
            .find(|s| s.field == field)
            .expect(field);
        let request = admin_mutation_request(
            spec,
            &args(&[("name", json!(target)), ("body", json!({}))]),
            &token(),
        )
        .expect(field);
        assert_eq!(request.method(), "POST");
        assert_eq!(
            request.uri().to_string(),
            format!("https://tagmanager.googleapis.com/tagmanager/v2/{target}{suffix}")
        );
        if field == "gtmReauthorizeEnvironment" {
            assert_eq!(request.body().as_ref(), b"{}");
        }
    }
    let target = "properties/1/dataStreams/2/sKAdNetworkConversionValueSchema/3";
    let spec = admin_mutations()
        .iter()
        .find(|s| s.field == "gaDeleteSKAdNetworkConversionValueSchema")
        .expect("spec");
    let request = admin_mutation_request(
        spec,
        &args(&[("name", json!(target)), ("confirm", json!(target))]),
        &token(),
    )
    .expect("request");
    assert_eq!(request.method(), "DELETE");
    assert_eq!(
        request.uri().to_string(),
        format!("https://analyticsadmin.googleapis.com/v1alpha/{target}")
    );
}

#[test]
fn unsupported_specs_are_documented_and_fail_closed() {
    use std::collections::BTreeSet;
    let expected = [
        "gaBatchGetAccountAccessBindings",
        "gaBatchGetPropertyAccessBindings",
    ]
    .into_iter()
    .collect::<BTreeSet<_>>();
    let actual = admin_mutations()
        .iter()
        .filter(|s| !s.supported)
        .map(|s| s.field)
        .chain(
            admin_queries()
                .iter()
                .filter(|s| !s.supported)
                .map(|s| s.field),
        )
        .collect::<BTreeSet<_>>();
    assert_eq!(actual, expected);
    for spec in admin_mutations().iter().filter(|s| !s.supported) {
        let arguments = args(&[
            ("name", json!("accounts/1")),
            ("confirm", json!("accounts/1")),
        ]);
        assert_eq!(
            admin_mutation_request(spec, &arguments, &token()).expect_err(spec.field),
            "mutation is unsupported"
        );
    }
    for spec in admin_queries().iter().filter(|s| !s.supported) {
        assert_eq!(
            admin_query_request(spec, &Map::new(), &token()).expect_err(spec.field),
            "query is unsupported"
        );
    }
}

#[tokio::test]
async fn registered_resolvers_publish_errors() {
    use noko_plugin_ganalytics_admin::register_admin_resolvers;
    use noko_tool_kit::{catalog::OperationKind, graphql::ResolverMap};
    let mut resolvers = ResolverMap::new();
    register_admin_resolvers(&mut resolvers, token(), CancellationToken::new());
    for (field, arguments, message) in [
        (
            "gaDeleteProperty",
            args(&[("name", json!("properties/1"))]),
            "delete confirmation is required",
        ),
        (
            "gaDeleteProperty",
            args(&[
                ("name", json!("properties/1")),
                ("confirm", json!("properties/2")),
            ]),
            "Confirmation must exactly match the target resource.",
        ),
        (
            "gaProvisionAccountTicket",
            Map::new(),
            "required mutation argument is missing",
        ),
    ] {
        let error = resolvers
            .get(&(OperationKind::Mutation, field.into()))
            .expect(field)
            .resolve(arguments)
            .await
            .expect_err(field);
        assert!(error.published);
        assert_eq!(error.message, message);
    }
}

#[test]
fn supported_operations_have_expected_http_contracts() {
    let mut cases: Vec<(&str, &str, String, String)> = Vec::new();
    for (field, target, suffix) in [
        (
            "gaAcknowledgeUserDataCollection",
            "properties/1",
            ":acknowledgeUserDataCollection",
        ),
        (
            "gaBatchCreateAccountAccessBindings",
            "accounts/1",
            "/accessBindings:batchCreate",
        ),
        (
            "gaBatchCreatePropertyAccessBindings",
            "properties/1",
            "/accessBindings:batchCreate",
        ),
        (
            "gaBatchDeleteAccountAccessBindings",
            "accounts/1",
            "/accessBindings:batchDelete",
        ),
        (
            "gaBatchDeletePropertyAccessBindings",
            "properties/1",
            "/accessBindings:batchDelete",
        ),
        (
            "gaBatchUpdateAccountAccessBindings",
            "accounts/1",
            "/accessBindings:batchUpdate",
        ),
        (
            "gaBatchUpdatePropertyAccessBindings",
            "properties/1",
            "/accessBindings:batchUpdate",
        ),
        (
            "gaCreateAccountAccessBinding",
            "accounts/1",
            "/accessBindings",
        ),
        (
            "gaCreatePropertyAccessBinding",
            "properties/1",
            "/accessBindings",
        ),
        ("gtmCreateUserPermission", "accounts/1", "/user_permissions"),
        (
            "gtmReauthorizeEnvironment",
            "accounts/1/containers/2/environments/3",
            ":reauthorize",
        ),
        (
            "gtmUndeleteVersion",
            "accounts/1/containers/2/versions/3",
            ":undelete",
        ),
    ] {
        cases.push((field, "POST", target.into(), format!("{target}{suffix}")));
    }
    for (field, method, target) in [
        (
            "gaUpdateAccountAccessBinding",
            "PATCH",
            "accounts/1/accessBindings/2",
        ),
        (
            "gaUpdatePropertyAccessBinding",
            "PATCH",
            "properties/1/accessBindings/2",
        ),
        (
            "gtmUpdateUserPermission",
            "PUT",
            "accounts/1/user_permissions/2",
        ),
        ("gaDeleteAccount", "DELETE", "accounts/1"),
        (
            "gaDeleteAccountAccessBinding",
            "DELETE",
            "accounts/1/accessBindings/2",
        ),
        ("gaDeleteDataStream", "DELETE", "properties/1/dataStreams/2"),
        (
            "gaDeleteEventCreateRule",
            "DELETE",
            "properties/1/dataStreams/2/eventCreateRules/3",
        ),
        (
            "gaDeleteEventEditRule",
            "DELETE",
            "properties/1/dataStreams/2/eventEditRules/3",
        ),
        (
            "gaDeleteMeasurementProtocolSecret",
            "DELETE",
            "properties/1/dataStreams/2/measurementProtocolSecrets/3",
        ),
        ("gaDeleteProperty", "DELETE", "properties/1"),
        (
            "gaDeletePropertyAccessBinding",
            "DELETE",
            "properties/1/accessBindings/2",
        ),
        (
            "gaDeleteSKAdNetworkConversionValueSchema",
            "DELETE",
            "properties/1/dataStreams/2/sKAdNetworkConversionValueSchema/3",
        ),
        ("gtmDeleteContainer", "DELETE", "accounts/1/containers/2"),
        (
            "gtmDeleteEnvironment",
            "DELETE",
            "accounts/1/containers/2/environments/3",
        ),
        (
            "gtmDeleteUserPermission",
            "DELETE",
            "accounts/1/user_permissions/2",
        ),
        (
            "gtmDeleteVersion",
            "DELETE",
            "accounts/1/containers/2/versions/3",
        ),
        (
            "gtmDeleteWorkspace",
            "DELETE",
            "accounts/1/containers/2/workspaces/3",
        ),
    ] {
        cases.push((field, method, target.into(), target.into()));
    }
    for (field, collection) in [
        ("gaDeleteAdSenseLink", "adSenseLinks"),
        ("gaDeleteBigQueryLink", "bigQueryLinks"),
        ("gaDeleteCalculatedMetric", "calculatedMetrics"),
        ("gaDeleteChannelGroup", "channelGroups"),
        ("gaDeleteConversionEvent", "conversionEvents"),
        (
            "gaDeleteDisplayVideo360AdvertiserLink",
            "displayVideo360AdvertiserLinks",
        ),
        (
            "gaDeleteDisplayVideo360AdvertiserLinkProposal",
            "displayVideo360AdvertiserLinkProposals",
        ),
        ("gaDeleteExpandedDataSet", "expandedDataSets"),
        ("gaDeleteFirebaseLink", "firebaseLinks"),
        ("gaDeleteGoogleAdsLink", "googleAdsLinks"),
        ("gaDeleteKeyEvent", "keyEvents"),
        (
            "gaDeleteReportingDataAnnotation",
            "reportingDataAnnotations",
        ),
        (
            "gaDeleteRollupPropertySourceLink",
            "rollupPropertySourceLinks",
        ),
        ("gaDeleteSearchAds360Link", "searchAds360Links"),
        ("gaDeleteSubpropertyEventFilter", "subpropertyEventFilters"),
        ("gtmDeleteClient", "clients"),
        ("gtmDeleteFolder", "folders"),
        ("gtmDeleteGtagConfig", "gtag_config"),
        ("gtmDeleteTag", "tags"),
        ("gtmDeleteTemplate", "templates"),
        ("gtmDeleteTransformation", "transformations"),
        ("gtmDeleteTrigger", "triggers"),
        ("gtmDeleteVariable", "variables"),
        ("gtmDeleteZone", "zones"),
    ] {
        let parent = if field.starts_with("gtm") {
            "accounts/1/containers/2/workspaces/3"
        } else {
            "properties/1"
        };
        let target = format!("{parent}/{collection}/4");
        cases.push((field, "DELETE", target.clone(), target));
    }
    assert_eq!(
        cases.len(),
        admin_mutations().iter().filter(|s| s.supported).count() - 6
    );
    for (field, method, target, path) in cases {
        let spec = admin_mutations()
            .iter()
            .find(|s| s.field == field)
            .expect(field);
        let request = admin_mutation_request(
            spec,
            &args(&[
                ("name", json!(target)),
                ("parent", json!(target)),
                ("confirm", json!(target)),
                ("body", json!({})),
            ]),
            &token(),
        )
        .expect(field);
        let base = if field.starts_with("gtm") {
            "https://tagmanager.googleapis.com/tagmanager/v2/"
        } else {
            "https://analyticsadmin.googleapis.com/v1alpha/"
        };
        assert_eq!(request.method(), method, "{field}");
        assert_eq!(
            request.uri().to_string(),
            format!("{base}{path}"),
            "{field}"
        );
    }
    for (field, target, path) in [
        (
            "gaAccountAccessBinding",
            "accounts/1/accessBindings/2",
            "accounts/1/accessBindings/2",
        ),
        (
            "gaAccountAccessBindings",
            "accounts/1",
            "accounts/1/accessBindings",
        ),
        (
            "gaPropertyAccessBinding",
            "properties/1/accessBindings/2",
            "properties/1/accessBindings/2",
        ),
        (
            "gaPropertyAccessBindings",
            "properties/1",
            "properties/1/accessBindings",
        ),
        (
            "gtmUserPermission",
            "accounts/1/user_permissions/2",
            "accounts/1/user_permissions/2",
        ),
        (
            "gtmUserPermissions",
            "accounts/1",
            "accounts/1/user_permissions",
        ),
    ] {
        let spec = admin_queries()
            .iter()
            .find(|s| s.field == field)
            .expect(field);
        let request = admin_query_request(spec, &args(&[(spec.argument, json!(target))]), &token())
            .expect(field);
        let base = if field.starts_with("gtm") {
            "https://tagmanager.googleapis.com/tagmanager/v2/"
        } else {
            "https://analyticsadmin.googleapis.com/v1alpha/"
        };
        assert_eq!(request.method(), "GET", "{field}");
        assert_eq!(
            request.uri().to_string(),
            format!("{base}{path}"),
            "{field}"
        );
    }
    assert_eq!(admin_queries().iter().filter(|s| s.supported).count(), 6);
}

#[tokio::test]
async fn query_dispatch_checks_success_rejection_and_invalid_json() {
    use noko_plugin_ganalytics_admin::dispatch_query;
    for (status, body, expected) in [
        (200, "{\"ok\":true}", Ok(json!({"ok": true}))),
        (403, "{}", Err("query request rejected")),
        (200, "not json", Err("query response was invalid JSON")),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v1alpha/accounts/1/accessBindings"))
            .respond_with(ResponseTemplate::new(status).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        let spec = admin_queries()
            .iter()
            .find(|s| s.field == "gaAccountAccessBindings")
            .unwrap();
        let mut req =
            admin_query_request(spec, &args(&[("parent", json!("accounts/1"))]), &token()).unwrap();
        *req.uri_mut() = format!("{}{}", server.uri(), req.uri().path())
            .parse()
            .unwrap();
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        });
        assert_eq!(
            dispatch_query(&client, req, &CancellationToken::new()).await,
            expected
        );
    }
}

#[test]
fn newly_supported_mutations_validate_and_encode_parameters() {
    for (field, target, path, extra) in [
        (
            "gaSubmitUserDeletion",
            "properties/1",
            "properties/1:submitUserDeletion",
            json!({"body": {"userId":"synthetic"}}),
        ),
        (
            "gtmCombineContainers",
            "accounts/1/containers/2",
            "accounts/1/containers/2:combine?containerId=a%26b&settingSource=current",
            json!({"containerId":"a&b", "settingSource":"current"}),
        ),
        (
            "gtmMoveTagId",
            "accounts/1/containers/2",
            "accounts/1/containers/2:move_tag_id?tagId=a%2Fb&copySettings=true",
            json!({"tagId":"a/b", "copySettings":true}),
        ),
        (
            "gtmLinkDestination",
            "accounts/1/containers/2",
            "accounts/1/containers/2/destinations:link?destinationId=a%26b",
            json!({"destinationId":"a&b"}),
        ),
        (
            "gtmDeleteBuiltInVariable",
            "accounts/1/containers/2/workspaces/3/built_in_variables",
            "accounts/1/containers/2/workspaces/3/built_in_variables?type=PAGE_URL&type=PAGE_HOSTNAME",
            json!({"type":["PAGE_URL","PAGE_HOSTNAME"]}),
        ),
    ] {
        let spec = admin_mutations().iter().find(|s| s.field == field).unwrap();
        let mut values = extra.as_object().unwrap().clone();
        values.insert("name".into(), json!(target));
        values.insert("parent".into(), json!(target));
        values.insert("confirm".into(), json!(target));
        let request = admin_mutation_request(spec, &values, &token()).unwrap();
        assert!(
            request.uri().to_string().ends_with(path),
            "{field}: {}",
            request.uri()
        );
    }
    let spec = admin_mutations()
        .iter()
        .find(|s| s.field == "gaProvisionAccountTicket")
        .unwrap();
    assert!(
        admin_mutation_request(spec, &args(&[("body", json!({}))]), &token())
            .unwrap()
            .uri()
            .path()
            .ends_with("/accounts:provisionAccountTicket")
    );
    for (field, bad) in [
        ("gaAcknowledgeUserDataCollection", "accounts/1"),
        ("gtmUndeleteVersion", "accounts/1/containers/2/workspaces/3"),
        ("gaBatchCreateAccountAccessBindings", "properties/1"),
    ] {
        let spec = admin_mutations().iter().find(|s| s.field == field).unwrap();
        assert!(
            admin_mutation_request(
                spec,
                &args(&[
                    ("name", json!(bad)),
                    ("parent", json!(bad)),
                    ("body", json!({}))
                ]),
                &token()
            )
            .is_err()
        );
    }
    let spec = admin_mutations()
        .iter()
        .find(|s| s.field == "gtmMoveTagId")
        .unwrap();
    assert!(
        admin_mutation_request(
            spec,
            &args(&[
                ("name", json!("accounts/1/containers/2")),
                ("tagId", json!("tag")),
                ("copySettings", json!("true"))
            ]),
            &token()
        )
        .is_err()
    );
}
