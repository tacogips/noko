use noko_plugin_ganalytics_core::{
    service::ApiService,
    tiers::{ADMIN_MUTATIONS, ADMIN_QUERIES},
};
use noko_plugin_ganalytics_write::capabilities::{MutationSpec, QueryKind, QueryParam};
use std::sync::LazyLock;

/// Fixed routing metadata for an administrative query.
#[derive(Clone, Copy, Debug)]
pub struct QuerySpec {
    pub field: &'static str,
    pub service: ApiService,
    pub argument: &'static str,
    pub path: &'static str,
    pub resource_pattern: &'static str,
    pub supported: bool,
}

static MUTATIONS: LazyLock<Vec<MutationSpec>> = LazyLock::new(|| {
    ADMIN_MUTATIONS
        .iter()
        .map(|&field| {
            let gtm = field.starts_with("gtm");
            let service = if gtm {
                ApiService::TagManagerV2
            } else {
                ApiService::AnalyticsAdminV1Alpha
            };
            let mut spec = MutationSpec {
                field,
                service,
                http_method: "POST",
                path_template: "",
                body_arg: None,
                update_mask_arg: None,
                query_params: &[],
                required_args: &[],
                supported: false,
            };
            if field.starts_with("gaDelete")
                || field.starts_with("gtmDelete") && field != "gtmDeleteBuiltInVariable"
            {
                spec.http_method = "DELETE";
                spec.path_template = "{name}";
                spec.required_args = &["name"];
                spec.supported = true;
            }
            match field {
                "gaProvisionAccountTicket" => {
                    spec.path_template = "accounts:provisionAccountTicket";
                    spec.body_arg = Some("body");
                    spec.required_args = &["body"];
                    spec.supported = true;
                }
                "gaSubmitUserDeletion" => {
                    spec.path_template = "{name}:submitUserDeletion";
                    spec.body_arg = Some("body");
                    spec.required_args = &["name", "body"];
                    spec.supported = true;
                }
                "gtmCombineContainers"
                | "gtmMoveTagId"
                | "gtmLinkDestination"
                | "gtmDeleteBuiltInVariable" => {
                    spec.path_template = match field {
                        "gtmCombineContainers" => "{name}:combine",
                        "gtmMoveTagId" => "{name}:move_tag_id",
                        "gtmLinkDestination" => "{parent}/destinations:link",
                        _ => "{name}",
                    };
                    spec.required_args = if field == "gtmLinkDestination" {
                        &["parent"]
                    } else {
                        &["name"]
                    };
                    spec.query_params = match field {
                        "gtmCombineContainers" => &[
                            QueryParam {
                                name: "containerId",
                                kind: QueryKind::String,
                                required: true,
                            },
                            QueryParam {
                                name: "settingSource",
                                kind: QueryKind::String,
                                required: false,
                            },
                        ],
                        "gtmMoveTagId" => &[
                            QueryParam {
                                name: "tagId",
                                kind: QueryKind::String,
                                required: true,
                            },
                            QueryParam {
                                name: "copySettings",
                                kind: QueryKind::Boolean,
                                required: false,
                            },
                        ],
                        "gtmLinkDestination" => &[QueryParam {
                            name: "destinationId",
                            kind: QueryKind::String,
                            required: true,
                        }],
                        _ => &[QueryParam {
                            name: "type",
                            kind: QueryKind::Strings,
                            required: true,
                        }],
                    };
                    if field == "gtmDeleteBuiltInVariable" {
                        spec.http_method = "DELETE";
                    }
                    spec.supported = true;
                }
                "gaAcknowledgeUserDataCollection" => {
                    spec.path_template = "{name}:acknowledgeUserDataCollection";
                    spec.body_arg = Some("body");
                    spec.required_args = &["name", "body"];
                    spec.supported = true;
                }
                "gaBatchCreateAccountAccessBindings" | "gaBatchCreatePropertyAccessBindings" => {
                    spec.path_template = "{parent}/accessBindings:batchCreate";
                    spec.body_arg = Some("body");
                    spec.required_args = &["parent", "body"];
                    spec.supported = true;
                }
                "gaBatchUpdateAccountAccessBindings" | "gaBatchUpdatePropertyAccessBindings" => {
                    spec.path_template = "{parent}/accessBindings:batchUpdate";
                    spec.body_arg = Some("body");
                    spec.required_args = &["parent", "body"];
                    spec.supported = true;
                }
                "gaBatchDeleteAccountAccessBindings" | "gaBatchDeletePropertyAccessBindings" => {
                    spec.path_template = "{parent}/accessBindings:batchDelete";
                    spec.body_arg = Some("body");
                    spec.required_args = &["parent", "body"];
                    spec.supported = true;
                }
                "gaCreateAccountAccessBinding"
                | "gaCreatePropertyAccessBinding"
                | "gtmCreateUserPermission" => {
                    spec.path_template = if gtm {
                        "{parent}/user_permissions"
                    } else {
                        "{parent}/accessBindings"
                    };
                    spec.body_arg = Some("body");
                    spec.required_args = &["parent", "body"];
                    spec.supported = true;
                }
                "gaUpdateAccountAccessBinding"
                | "gaUpdatePropertyAccessBinding"
                | "gtmUpdateUserPermission" => {
                    spec.http_method = if gtm { "PUT" } else { "PATCH" };
                    spec.path_template = "{name}";
                    spec.body_arg = Some("body");
                    spec.required_args = &["name", "body"];
                    spec.supported = true;
                }
                "gtmReauthorizeEnvironment" => {
                    spec.path_template = "{name}:reauthorize";
                    spec.body_arg = Some("body");
                    spec.required_args = &["name", "body"];
                    spec.supported = true;
                }
                "gtmUndeleteVersion" => {
                    spec.path_template = "{name}:undelete";
                    spec.required_args = &["name"];
                    spec.supported = true;
                }
                _ => {}
            }
            spec
        })
        .collect()
});

static QUERIES: LazyLock<Vec<QuerySpec>> = LazyLock::new(|| {
    ADMIN_QUERIES
        .iter()
        .map(|&field| {
            let gtm = field.starts_with("gtm");
            let list = field.ends_with("Bindings") || field.ends_with("Permissions");
            let batch = field.contains("BatchGet");
            QuerySpec {
                field,
                service: if gtm {
                    ApiService::TagManagerV2
                } else {
                    ApiService::AnalyticsAdminV1Alpha
                },
                argument: if list { "parent" } else { "name" },
                path: if list {
                    if gtm {
                        "{resource}/user_permissions"
                    } else {
                        "{resource}/accessBindings"
                    }
                } else {
                    "{resource}"
                },
                resource_pattern: match field {
                    "gaAccountAccessBinding" => "accounts/{id}/accessBindings/{binding}",
                    "gaPropertyAccessBinding" => "properties/{id}/accessBindings/{binding}",
                    "gaPropertyAccessBindings" | "gaBatchGetPropertyAccessBindings" => {
                        "properties/{id}"
                    }
                    "gtmUserPermission" => "accounts/{id}/user_permissions/{permission}",
                    _ => "accounts/{id}",
                },
                supported: !batch,
            }
        })
        .collect()
});

/// The complete administrative mutation registry.
#[must_use]
pub fn admin_mutations() -> &'static [MutationSpec] {
    &MUTATIONS
}
/// The complete administrative query registry.
#[must_use]
pub fn admin_queries() -> &'static [QuerySpec] {
    &QUERIES
}

pub(crate) fn delete_pattern(field: &str) -> Option<&'static str> {
    match field {
        "gtmDeleteBuiltInVariable" => {
            Some("accounts/{id}/containers/{container}/workspaces/{workspace}/built_in_variables")
        }
        "gaDeleteAccount" => Some("accounts/{id}"),
        "gaDeleteProperty" => Some("properties/{id}"),
        "gaDeleteAccountAccessBinding" => Some("accounts/{id}/accessBindings/{binding}"),
        "gaDeletePropertyAccessBinding" => Some("properties/{id}/accessBindings/{binding}"),
        "gaDeleteDataStream" => Some("properties/{id}/dataStreams/{stream}"),
        "gaDeleteEventCreateRule" => {
            Some("properties/{id}/dataStreams/{stream}/eventCreateRules/{rule}")
        }
        "gaDeleteEventEditRule" => {
            Some("properties/{id}/dataStreams/{stream}/eventEditRules/{rule}")
        }
        "gaDeleteMeasurementProtocolSecret" => {
            Some("properties/{id}/dataStreams/{stream}/measurementProtocolSecrets/{secret}")
        }
        "gaDeleteSKAdNetworkConversionValueSchema" => {
            Some("properties/{id}/dataStreams/{stream}/sKAdNetworkConversionValueSchema/{schema}")
        }
        "gtmDeleteContainer" => Some("accounts/{id}/containers/{container}"),
        "gtmDeleteUserPermission" => Some("accounts/{id}/user_permissions/{permission}"),
        "gtmDeleteEnvironment" => {
            Some("accounts/{id}/containers/{container}/environments/{environment}")
        }
        "gtmDeleteVersion" => Some("accounts/{id}/containers/{container}/versions/{version}"),
        "gtmDeleteWorkspace" => Some("accounts/{id}/containers/{container}/workspaces/{workspace}"),
        _ => None,
    }
}

pub(crate) fn delete_collection(field: &str) -> Option<(&'static str, &'static str)> {
    let collection = match field {
        "gaDeleteAdSenseLink" => "adSenseLinks",
        "gaDeleteBigQueryLink" => "bigQueryLinks",
        "gaDeleteCalculatedMetric" => "calculatedMetrics",
        "gaDeleteChannelGroup" => "channelGroups",
        "gaDeleteConversionEvent" => "conversionEvents",
        "gaDeleteDisplayVideo360AdvertiserLink" => "displayVideo360AdvertiserLinks",
        "gaDeleteDisplayVideo360AdvertiserLinkProposal" => "displayVideo360AdvertiserLinkProposals",
        "gaDeleteExpandedDataSet" => "expandedDataSets",
        "gaDeleteFirebaseLink" => "firebaseLinks",
        "gaDeleteGoogleAdsLink" => "googleAdsLinks",
        "gaDeleteKeyEvent" => "keyEvents",
        "gaDeleteReportingDataAnnotation" => "reportingDataAnnotations",
        "gaDeleteRollupPropertySourceLink" => "rollupPropertySourceLinks",
        "gaDeleteSearchAds360Link" => "searchAds360Links",
        "gaDeleteSubpropertyEventFilter" => "subpropertyEventFilters",
        "gtmDeleteClient" => "clients",
        "gtmDeleteFolder" => "folders",
        "gtmDeleteGtagConfig" => "gtag_config",
        "gtmDeleteTag" => "tags",
        "gtmDeleteTemplate" => "templates",
        "gtmDeleteTransformation" => "transformations",
        "gtmDeleteTrigger" => "triggers",
        "gtmDeleteVariable" => "variables",
        "gtmDeleteZone" => "zones",
        _ => return None,
    };
    Some((
        if field.starts_with("gtm") {
            "accounts/{id}/containers/{container}/workspaces/{workspace}"
        } else {
            "properties/{id}"
        },
        collection,
    ))
}
