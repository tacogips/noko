use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "WrikeTier.rank",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "tierIncludes",
        }),
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "tierIncludes",
        kind: AdapterKind::Direct {
            call: tier_includes,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "wrikeLinkedCrates",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-wrike-core",
            item: "tier crate linkage",
            why: "Executable package linkage is expressed in Cargo manifests, not a runtime function.",
        }),
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "validWrikeGraphQL",
        kind: AdapterKind::Relational {
            call: valid_graphql,
            relation: same_redirect,
            why: "A synthetic ASCII document realizes the supplied byte, root-field, and depth counts; only realizable bounded inputs are supported.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "highestSeverity",
        kind: AdapterKind::Direct { call: severity },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "wrikeAllowedHosts",
        kind: AdapterKind::Relational {
            call: allowed_hosts,
            relation: same_redirect,
            why: "Each modeled host is independently probed through the production redirect decision; this cannot discover additional hosts.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "wrikeRedirectDecision",
        kind: AdapterKind::Relational {
            call: redirect,
            relation: same_redirect,
            why: "The adapter projects Rust's credential-stripping decision onto headers, restricted to the supported origin and valid URL inputs.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "wrikeRetryDecision",
        kind: AdapterKind::Direct { call: retry },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeTier",
        function: "reconcileOutbox",
        kind: AdapterKind::Direct { call: reconcile },
    },
];

fn num(v: &Value) -> Result<usize, AdapterError> {
    crate::canon::decode_u64(v)
        .map_err(|_| AdapterError::Decode("number".into()))?
        .try_into()
        .map_err(|_| AdapterError::Domain("number".into()))
}
fn tier(v: &Value) -> Result<noko_plugin_wrike_core::Tier, AdapterError> {
    use noko_plugin_wrike_core::Tier;
    Ok(match v["kind"].as_str() {
        Some("reader") => Tier::Reader,
        Some("writer") => Tier::Writer,
        Some("admin") => Tier::Admin,
        _ => return Err(AdapterError::Decode("tier".into())),
    })
}
fn tier_includes(v: &Value) -> Result<Value, AdapterError> {
    Ok(json!(tier(&v["held"])? >= tier(&v["required"])?))
}
fn severity(v: &Value) -> Result<Value, AdapterError> {
    let codes = v["codes"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("codes".into()))?
        .iter()
        .map(|x| u8::try_from(num(x)?).map_err(|_| AdapterError::Domain("code".into())))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(json!(
        noko_plugin_wrike_core::highest_severity(&codes).to_string()
    ))
}
fn reconcile(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_wrike_core::ReconcileOutcome as O;
    let x = &v["inp"];
    let b = |k: &str| x[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let r = noko_plugin_wrike_core::reconcile_outbox(
        num(&x["pagesScanned"])?,
        b("truncated")?,
        b("repeatedCursor")?,
        num(&x["correlationMatches"])?,
    );
    Ok(
        json!({"kind":match r{O::Delivered=>"delivered",O::RemainUncertain=>"remainUncertain",O::ConflictDuplicate=>"conflictDuplicate"},"fields":{}}),
    )
}

fn retry(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_wrike_core::RetryDecision as D;
    let boolean = |k: &str| v[k].as_bool().ok_or_else(|| AdapterError::Decode(k.into()));
    let status = if v["status"].is_null() {
        None
    } else {
        Some(u16::try_from(num(&v["status"])?).map_err(|_| AdapterError::Domain("status".into()))?)
    };
    let attempt = num(&v["attempt"])?;
    if attempt == usize::MAX {
        return Err(AdapterError::Domain("attempt overflow".into()));
    }
    let result = noko_plugin_wrike_core::retry_decision(
        boolean("isGet")?,
        boolean("didRefresh")?,
        status,
        attempt,
        num(&v["maxAttempts"])?,
    );
    Ok(
        json!({"kind": match result { D::Retry=>"retry", D::RefreshOnce=>"refreshOnce", D::Stop=>"stop", D::OutcomeUnknown=>"outcomeUnknown" }, "fields": {}}),
    )
}

fn same_redirect(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}
fn redirect(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_wrike_core::{RedirectDecision, auth::AuthConfig};
    let req = &v["req"];
    let string = |k: &str| {
        req[k]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(k.into()))
    };
    let boolean = |k: &str| {
        req[k]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(k.into()))
    };
    if string("originHost")? != "www.wrike.com" {
        return Err(AdapterError::Domain("originHost".into()));
    }
    let target_host = string("targetHost")?;
    if !target_host
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-')
        || target_host.is_empty()
    {
        return Err(AdapterError::Domain("targetHost".into()));
    }
    let scheme = string("scheme")?;
    if scheme != "http" && scheme != "https" {
        return Err(AdapterError::Domain("scheme".into()));
    }
    let port =
        u16::try_from(num(&req["port"])?).map_err(|_| AdapterError::Domain("port".into()))?;
    let user = if boolean("hasUserinfo")? { "user@" } else { "" };
    let origin = AuthConfig::from_env(&Default::default())
        .map_err(|_| AdapterError::Rust("default auth config".into()))?
        .api_base_url;
    let target = origin
        .join(&format!("{scheme}://{user}{target_host}:{port}/api/v4"))
        .map_err(|_| AdapterError::Domain("target URL".into()))?;
    let method = (if boolean("isGet")? { "GET" } else { "POST" })
        .parse()
        .map_err(|_| AdapterError::Domain("method".into()))?;
    let headers = req["headers"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("headers".into()))?;
    let mut projected = Vec::new();
    let decision = noko_plugin_wrike_core::redirect_decision(
        &method,
        &origin,
        &target,
        num(&req["hopCount"])?,
    );
    for header in headers {
        let pair = header
            .as_array()
            .filter(|p| p.len() == 2)
            .ok_or_else(|| AdapterError::Decode("header".into()))?;
        let name = pair[0]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("header name".into()))?;
        let value = pair[1]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("header value".into()))?;
        if decision != RedirectDecision::FollowWithoutCredentials
            || !["authorization", "proxy-authorization", "cookie"]
                .contains(&name.to_ascii_lowercase().as_str())
        {
            projected.push(json!([name, value]));
        }
    }
    Ok(match decision {
        RedirectDecision::Refuse => json!({"kind":"refuse"}),
        _ => json!({"kind":"follow","headers":projected}),
    })
}

fn allowed_hosts(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let mut accepted = Vec::new();
    for host in ["www.wrike.com", "app-eu.wrike.com", "app-us2.wrike.com"] {
        let req = json!({"req":{"isGet":true,"originHost":"www.wrike.com","scheme":"https","targetHost":host,"port":"443","hasUserinfo":false,"hopCount":"0","headers":[]}});
        if redirect(&req)?["kind"] == "follow" {
            accepted.push(host);
        }
    }
    Ok(json!(accepted))
}

fn valid_graphql(v: &Value) -> Result<Value, AdapterError> {
    let chars = num(&v["chars"])?;
    let roots = num(&v["roots"])?;
    let depth = num(&v["depth"])?;
    if roots == 0 || depth == 0 || roots > 32 || depth > 32 || chars > 131_072 {
        return Err(AdapterError::Domain(
            "unrealizable GraphQL dimensions".into(),
        ));
    }
    let mut document = String::from("{");
    for _ in 1..roots {
        document.push_str(" a");
    }
    document.push_str(" a");
    for _ in 1..depth {
        document.push_str(" { a");
    }
    for _ in 1..depth {
        document.push_str(" }");
    }
    document.push_str(" }");
    if document.len() > chars {
        return Err(AdapterError::Domain(
            "document too short for dimensions".into(),
        ));
    }
    document.push_str(&" ".repeat(chars - document.len()));
    Ok(json!(
        noko_plugin_wrike_core::graphql::parse(&document).is_ok()
    ))
}
