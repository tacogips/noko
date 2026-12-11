use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_ganalytics_core::{scopes::ScopeRequirement, service::ApiService};
use serde_json::{Value, json};
use url::Url;

const MODULE: &str = "Plugins.Google.AnalyticsApis";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "scopeMonotoneSpec",
        kind: AdapterKind::Direct {
            call: scope_monotone_actual,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "mutationRequestOutcome",
        kind: AdapterKind::Direct {
            call: mutation_request_outcome,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "tierDenied",
        kind: AdapterKind::Direct { call: tier_denied },
    },
    AdapterEntry {
        module: MODULE,
        function: "mutationRequestUnsupported",
        kind: AdapterKind::Direct {
            call: mutation_request_unsupported,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "accountRequest",
        kind: AdapterKind::Direct {
            call: account_request,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "knownTier",
        kind: AdapterKind::Direct { call: known_tier },
    },
    AdapterEntry {
        module: MODULE,
        function: "profileIdsAreUnique",
        kind: AdapterKind::Direct {
            call: profile_ids_are_unique,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "selectionDepth",
        kind: AdapterKind::Direct {
            call: selection_depth,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "matchesResourcePattern",
        kind: AdapterKind::Direct {
            call: matches_resource_pattern,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "permitsUrl",
        kind: AdapterKind::Direct { call: permits_url },
    },
    AdapterEntry {
        module: MODULE,
        function: "permitsRedirect",
        kind: AdapterKind::Direct {
            call: permits_redirect,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "deleteConfirmValid",
        kind: AdapterKind::Direct {
            call: confirm_delete,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "scopeSatisfied",
        kind: AdapterKind::Direct {
            call: scope_satisfied,
        },
    },
];

fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    v.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn boolean(v: &Value, key: &str) -> Result<bool, AdapterError> {
    v.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn service(v: &Value) -> Result<ApiService, AdapterError> {
    match string(v, "host")? {
        "analyticsadmin.googleapis.com" => Ok(ApiService::AnalyticsAdminV1Beta),
        "analyticsdata.googleapis.com" => Ok(ApiService::AnalyticsDataV1Beta),
        "tagmanager.googleapis.com" => Ok(ApiService::TagManagerV2),
        _ => Err(AdapterError::Domain("unknown service host".into())),
    }
}
fn url(v: &Value, host_key: &str) -> Result<Url, AdapterError> {
    let scheme = string(v, "scheme")?;
    let host = string(v, host_key)?;
    let port =
        crate::canon::decode_u64(&v["port"]).map_err(|_| AdapterError::Decode("port".into()))?;
    let user = if boolean(v, "hasUser")? { "user" } else { "" };
    let password = if boolean(v, "hasPassword")? {
        ":pass"
    } else {
        ""
    };
    let authority = if user.is_empty() && password.is_empty() {
        String::new()
    } else {
        format!("{user}{password}@")
    };
    Url::parse(&format!("{scheme}://{authority}{host}:{port}/"))
        .map_err(|_| AdapterError::Decode("url".into()))
}
fn permits_url(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(service(v)?.permits_url(&url(v, "urlHost")?)))
}
fn permits_redirect(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(service(v)?.permits_redirect(
        boolean(v, "isGet")?,
        &url(&v["source"], "host")?,
        &url(&v["target"], "host")?
    )))
}
fn confirm_delete(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_ganalytics_admin::confirm_delete(string(v, "target")?, string(v, "confirm")?)
            .is_ok()
    ))
}
fn scope_satisfied(v: &Value) -> Result<Value, AdapterError> {
    use ScopeRequirement::*;
    let requirements = [
        AnalyticsReadonly,
        AnalyticsEdit,
        AnalyticsFull,
        AnalyticsManageUsers,
        AnalyticsManageUsersReadonly,
        TagManagerReadonly,
        TagManagerEditContainers,
        TagManagerEditContainerVersions,
        TagManagerPublish,
        TagManagerDeleteContainers,
        TagManagerManageAccounts,
        TagManagerManageUsers,
    ];
    let accepted: Vec<&str> = v["accepted"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("accepted".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .ok_or_else(|| AdapterError::Decode("accepted".into()))
        })
        .collect::<Result<_, _>>()?;
    let requirement = requirements
        .into_iter()
        .find(|r| r.accepted_suffixes() == accepted)
        .ok_or_else(|| AdapterError::Domain("unknown accepted scopes".into()))?;
    let granted: Vec<String> = v["granted"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("granted".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("granted".into()))
        })
        .collect::<Result<_, _>>()?;
    Ok(json!(requirement.is_satisfied(&granted)))
}

fn matches_resource_pattern(v: &Value) -> Result<Value, AdapterError> {
    let patterns: Vec<&str> = v["patterns"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("patterns".into()))?
        .iter()
        .map(|v| {
            v.as_str()
                .ok_or_else(|| AdapterError::Decode("patterns".into()))
        })
        .collect::<Result<_, _>>()?;
    Ok(json!(
        noko_plugin_ganalytics_core::resources::matches_resource_pattern(
            string(v, "value")?,
            &patterns
        )
    ))
}

fn selection_depth(v: &Value) -> Result<Value, AdapterError> {
    use noko_tool_kit::graphql::ast::Field;
    let number = |x: &Value| -> Result<usize, AdapterError> {
        let n = crate::canon::decode_u64(x).map_err(|_| AdapterError::Decode("depth".into()))?;
        usize::try_from(n).map_err(|_| AdapterError::Decode("depth".into()))
    };
    let depth = number(&v["depth"])?;
    let levels = v["levels"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("levels".into()))?;
    let fields = levels
        .iter()
        .map(|v| {
            let n = number(v)?;
            if n > 128 {
                return Err(AdapterError::Domain("chain too deep".into()));
            }
            let mut field = Field {
                name: "field".into(),
                alias: None,
                arguments: vec![],
                selection: vec![],
            };
            for _ in 0..n {
                field = Field {
                    name: "field".into(),
                    alias: None,
                    arguments: vec![],
                    selection: vec![field],
                };
            }
            Ok(field)
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    Ok(json!(
        noko_plugin_ganalytics_core::formal_hooks::selection_depth(&fields, depth)
    ))
}

fn profile_ids_are_unique(v: &Value) -> Result<Value, AdapterError> {
    let ids: Vec<&str> = v["ids"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("ids".into()))?
        .iter()
        .map(|v| v.as_str().ok_or_else(|| AdapterError::Decode("ids".into())))
        .collect::<Result<_, _>>()?;
    Ok(json!(ids.iter().all(|id| id.is_ascii()).then(|| {
        noko_plugin_ganalytics_core::profiles::profile_ids_are_unique(ids.iter().copied())
    })))
}

fn known_tier(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_ganalytics_core::tiers::{Tier, known_tier};
    let tier = known_tier(string(v, "field")?, boolean(v, "mutation")?);
    Ok(json!(tier.map(|t| match t {
        Tier::Reader => "reader",
        Tier::Writer => "writer",
        Tier::Admin => "admin",
    })))
}

fn account_request(v: &Value) -> Result<Value, AdapterError> {
    let token = noko_plugin_ganalytics_core::secret::SecretValue::new("synthetic-token".into());
    Ok(json!(
        noko_plugin_ganalytics_read::account::account_request(string(v, "name")?, &token)
            .ok()
            .map(|request| request.uri().to_string())
    ))
}

fn tier_denied(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_ganalytics_core::tiers::Tier;
    let tier = match string(v, "tier")? {
        "reader" => Tier::Reader,
        "writer" => Tier::Writer,
        "admin" => Tier::Admin,
        _ => return Err(AdapterError::Domain("unknown tier".into())),
    };
    let field = string(v, "field")?;
    let operation = if boolean(v, "mutation")? {
        "mutation"
    } else {
        "query"
    };
    let args = vec![
        "graphql".to_owned(),
        "query".to_owned(),
        format!("{operation} {{ {field} }}"),
    ];
    let catalog = noko_plugin_ganalytics_write::writer_catalog();
    let result = noko_plugin_ganalytics_cli::prepare_command(&args, &catalog, tier);
    Ok(json!(
        matches!(result, Err(ref error) if error == "operation requires a higher tier")
    ))
}

fn mutation_request_unsupported(v: &Value) -> Result<Value, AdapterError> {
    let field = string(v, "field")?;
    let supplied = v["unsupported"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("unsupported".into()))?;
    let actual: Vec<&str> = noko_plugin_ganalytics_write::capabilities::MUTATIONS
        .iter()
        .filter(|spec| !spec.supported)
        .map(|spec| spec.field)
        .collect();
    let supplied: Vec<&str> = supplied
        .iter()
        .map(|value| {
            value
                .as_str()
                .ok_or_else(|| AdapterError::Decode("unsupported".into()))
        })
        .collect::<Result<_, _>>()?;
    // A replay snapshot may be a subset (oracle examples are intentionally small).
    // It must classify the requested operation exactly as the live catalog does.
    if !supplied.iter().all(|name| actual.contains(name))
        || supplied.contains(&field) != actual.contains(&field)
    {
        return Err(AdapterError::Domain("unsupported catalog mismatch".into()));
    }
    let spec = noko_plugin_ganalytics_write::capabilities::MUTATIONS
        .iter()
        .find(|spec| spec.field == field)
        .ok_or_else(|| AdapterError::Domain("unknown mutation".into()))?;
    let token = noko_plugin_ganalytics_core::secret::SecretValue::new("synthetic-token".into());
    let result =
        noko_plugin_ganalytics_write::mutation_request(spec, &serde_json::Map::new(), &token);
    Ok(json!(matches!(result, Err("mutation is unsupported"))))
}

fn mutation_request_outcome(v: &Value) -> Result<Value, AdapterError> {
    if mutation_request_unsupported(v)? == json!(true) {
        Ok(Value::Null)
    } else {
        Err(AdapterError::Domain(
            "supported mutation outcome requires valid arguments".into(),
        ))
    }
}

fn scope_monotone_actual(v: &Value) -> Result<Value, AdapterError> {
    let original = scope_satisfied(v)?;
    let extended = scope_satisfied(&json!({"accepted": v["accepted"], "granted": v["extended"]}))?;
    let original = original
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("original".into()))?;
    let extended = extended
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("extended".into()))?;
    Ok(json!(!original || extended))
}
