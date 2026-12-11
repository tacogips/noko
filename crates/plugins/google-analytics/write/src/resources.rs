use noko_plugin_ganalytics_core::resources::matches_resource_pattern;

/// Validate each mutation's resource against its documented resource hierarchy.
pub(crate) fn valid(field: &str, value: &str) -> bool {
    let property = "properties/{id}";
    let account = "accounts/{id}";
    let stream = "properties/{id}/dataStreams/{stream}";
    let container = "accounts/{id}/containers/{container}";
    let workspace = "accounts/{id}/containers/{container}/workspaces/{workspace}";
    let fixed = match field {
        "gaAcknowledgeUserDataCollection" | "gaSubmitUserDeletion" => Some(property),
        "gaBatchCreateAccountAccessBindings"
        | "gaBatchUpdateAccountAccessBindings"
        | "gaBatchDeleteAccountAccessBindings"
        | "gaCreateAccountAccessBinding"
        | "gtmCreateUserPermission"
        | "gaUpdateAccount" => Some(account),
        "gaBatchCreatePropertyAccessBindings"
        | "gaBatchUpdatePropertyAccessBindings"
        | "gaBatchDeletePropertyAccessBindings"
        | "gaCreatePropertyAccessBinding" => Some(property),
        "gaUpdateAccountAccessBinding" => Some("accounts/{id}/accessBindings/{binding}"),
        "gaUpdatePropertyAccessBinding" => Some("properties/{id}/accessBindings/{binding}"),
        "gtmUpdateUserPermission" => Some("accounts/{id}/user_permissions/{permission}"),
        "gtmReauthorizeEnvironment" => {
            Some("accounts/{id}/containers/{container}/environments/{environment}")
        }
        "gtmUndeleteVersion" => Some("accounts/{id}/containers/{container}/versions/{version}"),
        "gtmCombineContainers" | "gtmMoveTagId" | "gtmLinkDestination" | "gtmCreateEnvironment" => {
            Some(container)
        }
        "gtmDeleteBuiltInVariable" => {
            Some("accounts/{id}/containers/{container}/workspaces/{workspace}/built_in_variables")
        }
        "gaCreateMeasurementProtocolSecret"
        | "gaCreateSKAdNetworkConversionValueSchema"
        | "gaReorderEventEditRules" => Some(stream),
        "gaUpdateEnhancedMeasurementSettings" => {
            Some("properties/{id}/dataStreams/{stream}/enhancedMeasurementSettings")
        }
        "gaUpdateStreamDataRedactionSettings" => {
            Some("properties/{id}/dataStreams/{stream}/dataRedactionSettings")
        }
        "gaUpdateSubpropertySyncConfig" => Some("properties/{id}/subpropertySyncConfigs/{config}"),
        _ => None,
    };
    if let Some(pattern) = fixed {
        return matches_resource_pattern(value, &[pattern]);
    }
    if field.starts_with("gtmCreate") {
        return matches_resource_pattern(value, &[workspace]);
    }
    if field.starts_with("gaCreate") {
        return matches_resource_pattern(value, &[property]);
    }
    let suffix = field
        .strip_prefix("gtmUpdate")
        .or_else(|| field.strip_prefix("gtmRevert"));
    if let Some(name) = suffix {
        let collection = match name {
            "GtagConfig" => "gtag_config".to_string(),
            "Environment" => "environments".to_string(),
            _ => plural(name),
        };
        let parent = if name == "Environment" {
            container
        } else {
            workspace
        };
        return matches_resource_pattern(value, &[&format!("{parent}/{collection}/{{id}}")]);
    }
    let suffix = field
        .strip_prefix("gaUpdate")
        .or_else(|| field.strip_prefix("gaArchive"))
        .or_else(|| field.strip_prefix("gaApprove"))
        .or_else(|| field.strip_prefix("gaCancel"));
    if let Some(name) = suffix {
        let collection = if name == "SKAdNetworkConversionValueSchema" {
            "sKAdNetworkConversionValueSchema".to_string()
        } else {
            plural(name)
        };
        let parent =
            if name == "MeasurementProtocolSecret" || name == "SKAdNetworkConversionValueSchema" {
                stream
            } else {
                property
            };
        return matches_resource_pattern(value, &[&format!("{parent}/{collection}/{{id}}")]);
    }
    false
}

fn plural(name: &str) -> String {
    let mut chars = name.chars();
    match chars.next() {
        Some(first) => format!("{}{}s", first.to_ascii_lowercase(), chars.as_str()),
        None => String::new(),
    }
}
