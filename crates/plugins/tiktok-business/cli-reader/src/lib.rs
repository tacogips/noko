#![forbid(unsafe_code)]

use noko_plugin_tiktok_core::{
    error::TikTokError,
    http::{TikTokExecutor, TikTokRequest},
    retry::Mode,
};
use noko_tool_kit::EnvMap;
use serde_json::{Value, json};

/// Execute a read operation with explicit invocation environment.
pub async fn run(args: &[String], env: &EnvMap) -> Result<Value, TikTokError> {
    run_with_deps(
        args,
        env,
        &noko_clock::SystemClock,
        &TikTokExecutor::default(),
    )
    .await
}

/// Execute a reader operation using explicitly supplied clock and transport.
pub async fn run_with_deps(
    args: &[String],
    env: &EnvMap,
    clock: &dyn noko_clock::Clock,
    executor: &TikTokExecutor,
) -> Result<Value, TikTokError> {
    if args.first().is_some_and(|v| v == "catalog")
        && args.get(1).is_some_and(|v| v == "show")
        && args.len() == 2
    {
        return Ok(
            json!({"operations": ["advertisers.list", "advertisers.get", "campaigns.list", "adgroups.list", "ads.list", "reports.integrated"]}),
        );
    }
    if args.first().is_some_and(|v| v == "config") && args.get(1).is_some_and(|v| v == "validate") {
        let explicit = match &args[2..] {
            [] => None,
            [flag, path] if flag == "--config" && !path.starts_with("--") => {
                Some(std::path::Path::new(path))
            }
            _ => {
                return Err(TikTokError::InvalidArgument(
                    "invalid config options".into(),
                ));
            }
        };
        let path = noko_plugin_tiktok_core::profile::config_path(explicit, env)?;
        noko_plugin_tiktok_core::profile::load(&path)?;
        return Ok(json!({"valid":true}));
    }
    let first = args
        .first()
        .ok_or_else(|| TikTokError::InvalidArgument("operation is required".into()))?;
    let multi = args.get(1).is_some_and(|value| !value.starts_with('-'));
    let operation = if multi {
        format!("{}.{}", first, args[1])
    } else {
        first.clone()
    };
    let start = if multi { 2 } else { 1 };
    let mut path = noko_plugin_tiktok_read::operation_path(&operation)?.to_owned();
    let (pairs, remainder) = args[start..].as_chunks::<2>();
    let mut flags = std::collections::BTreeMap::new();
    for pair in pairs {
        if !matches!(
            pair[0].as_str(),
            "--config"
                | "--profile"
                | "--request"
                | "--request-file"
                | "--advertiser-id"
                | "--ids"
                | "--page"
                | "--page-size"
        ) || pair[1].starts_with("--")
            || flags.insert(pair[0].as_str(), pair[1].as_str()).is_some()
        {
            return Err(TikTokError::InvalidArgument("invalid reader option".into()));
        }
    }
    if !remainder.is_empty()
        || (flags.contains_key("--request") && flags.contains_key("--request-file"))
    {
        return Err(TikTokError::InvalidArgument(
            "invalid reader options".into(),
        ));
    }
    let config_path = noko_plugin_tiktok_core::profile::config_path(
        flags.get("--config").map(std::path::Path::new),
        env,
    )?;
    let config = noko_plugin_tiktok_core::profile::load(&config_path)?;
    let profile = config.select(flags.get("--profile").copied().unwrap_or(""), "reader")?;
    if !profile.operations.iter().any(|op| op == &operation) {
        return Err(TikTokError::UnauthorizedOperation(
            "operation is not allowed".into(),
        ));
    }
    let raw = if let Some(file) = flags.get("--request-file") {
        if operation != "reports.integrated" {
            return Err(TikTokError::InvalidArgument(
                "request file is only supported for reports".into(),
            ));
        }
        String::from_utf8(
            noko_plugin_tiktok_core::fs::read_private(std::path::Path::new(file))
                .map_err(|_| TikTokError::InvalidArgument("unsafe report request file".into()))?,
        )
        .map_err(|_| TikTokError::InvalidArgument("invalid request file".into()))?
    } else {
        flags.get("--request").copied().unwrap_or("{}").to_owned()
    };
    noko_plugin_tiktok_core::json::verify_no_duplicate_keys(&raw)
        .map_err(|_| TikTokError::InvalidArgument("invalid JSON arguments".into()))?;
    let mut params: Value = serde_json::from_str(&raw)
        .map_err(|_| TikTokError::InvalidArgument("invalid JSON arguments".into()))?;
    if let Some(map) = params.as_object_mut() {
        if let Some(id) = flags.get("--advertiser-id")
            && map.insert("advertiser_id".into(), json!(id)).is_some()
        {
            return Err(TikTokError::InvalidArgument("duplicate advertiser".into()));
        }
        for (flag, key) in [("--page", "page"), ("--page-size", "page_size")] {
            if let Some(value) = flags.get(flag) {
                let number = value
                    .parse::<u32>()
                    .map_err(|_| TikTokError::InvalidArgument("invalid pagination".into()))?;
                if map.insert(key.into(), json!(number)).is_some() {
                    return Err(TikTokError::InvalidArgument("duplicate pagination".into()));
                }
            }
        }
        if let Some(ids) = flags.get("--ids") {
            let list: Vec<&str> = ids.split(',').collect();
            if list.is_empty()
                || list.len() > 100
                || list.iter().any(|id| {
                    id.is_empty()
                        || id.len() > 64
                        || !id
                            .bytes()
                            .next()
                            .is_some_and(|b| (b'1'..=b'9').contains(&b))
                        || !id.bytes().all(|b| b.is_ascii_digit())
                })
                || list
                    .iter()
                    .copied()
                    .collect::<std::collections::HashSet<_>>()
                    .len()
                    != list.len()
            {
                return Err(TikTokError::InvalidArgument("invalid resource ids".into()));
            }
            let key = match operation.as_str() {
                "campaigns.list" => "campaign_ids",
                "adgroups.list" => "adgroup_ids",
                "ads.list" => "ad_ids",
                _ => return Err(TikTokError::InvalidArgument("ids not supported".into())),
            };
            map.insert("filtering".into(), json!({key:list}));
        }
    }
    let object = params
        .as_object()
        .ok_or_else(|| TikTokError::InvalidArgument("arguments must be an object".into()))?;
    let allowed: &[&str] = match operation.as_str() {
        "advertisers.list" => &[],
        "advertisers.get" => &["advertiser_id"],
        "campaigns.list" | "adgroups.list" | "ads.list" => {
            &["advertiser_id", "page", "page_size", "filtering"]
        }
        "reports.integrated" => &[
            "advertiser_id",
            "start_date",
            "end_date",
            "page",
            "page_size",
            "data_level",
            "dimensions",
            "metrics",
        ],
        _ => return Err(TikTokError::InvalidArgument("unknown operation".into())),
    };
    if object.keys().any(|key| !allowed.contains(&key.as_str())) {
        return Err(TikTokError::InvalidArgument("unknown request field".into()));
    }
    if let Some(advertiser) = object.get("advertiser_id").and_then(Value::as_str) {
        if !profile.advertiser_ids.iter().any(|id| id == advertiser) {
            return Err(TikTokError::UnauthorizedOperation(
                "advertiser is not allowed".into(),
            ));
        }
    } else if operation != "advertisers.list" {
        return Err(TikTokError::InvalidArgument(
            "advertiser_id is required".into(),
        ));
    }
    if operation == "reports.integrated" {
        let level = object
            .get("data_level")
            .and_then(Value::as_str)
            .unwrap_or("");
        if !matches!(
            level,
            "AUCTION_ADVERTISER" | "AUCTION_CAMPAIGN" | "AUCTION_ADGROUP" | "AUCTION_AD"
        ) {
            return Err(TikTokError::InvalidArgument(
                "invalid report data level".into(),
            ));
        }
        for (key, allowed) in [
            (
                "dimensions",
                &[
                    "advertiser_id",
                    "campaign_id",
                    "adgroup_id",
                    "ad_id",
                    "stat_time_day",
                ][..],
            ),
            (
                "metrics",
                &[
                    "spend",
                    "impressions",
                    "clicks",
                    "ctr",
                    "cpc",
                    "cpm",
                    "reach",
                    "conversion",
                    "cost_per_conversion",
                    "video_play_actions",
                ][..],
            ),
        ] {
            let values = object
                .get(key)
                .and_then(Value::as_array)
                .filter(|v| !v.is_empty())
                .ok_or_else(|| TikTokError::InvalidArgument("invalid report fields".into()))?;
            let mut seen = std::collections::HashSet::new();
            for value in values {
                let value = value
                    .as_str()
                    .ok_or_else(|| TikTokError::InvalidArgument("invalid report field".into()))?;
                if !allowed.contains(&value) || !seen.insert(value) {
                    return Err(TikTokError::InvalidArgument("invalid report field".into()));
                }
            }
        }
        let parse = |key| {
            object
                .get(key)
                .and_then(Value::as_str)
                .and_then(|v| chrono::NaiveDate::parse_from_str(v, "%Y-%m-%d").ok())
                .ok_or_else(|| TikTokError::InvalidArgument("invalid report dates".into()))
        };
        noko_plugin_tiktok_read::validate_report_dates(
            parse("start_date")?,
            parse("end_date")?,
            clock,
        )?;
    }
    let pagination = |key: &str, default: u64| -> Result<u32, TikTokError> {
        let value = match object.get(key) {
            Some(value) => value
                .as_u64()
                .ok_or_else(|| TikTokError::InvalidArgument("invalid pagination".into()))?,
            None => default,
        };
        u32::try_from(value).map_err(|_| TikTokError::InvalidArgument("invalid pagination".into()))
    };
    let page = pagination("page", 1)?;
    let page_size = pagination("page_size", 100)?;
    noko_plugin_tiktok_read::validate_pagination(page, page_size)?;
    let token = env
        .get(&profile.access_token_environment_variable)
        .filter(|s| !s.is_empty())
        .ok_or(TikTokError::MissingCredential)?;
    let app_secret = if operation == "advertisers.list" {
        Some(
            env.get(
                profile
                    .app_secret_environment_variable
                    .as_ref()
                    .ok_or(TikTokError::MissingCredential)?,
            )
            .filter(|s| !s.is_empty())
            .ok_or(TikTokError::MissingCredential)?
            .as_str(),
        )
    } else {
        None
    };
    let mut query = form_urlencoded::Serializer::new(String::new());
    for (key, value) in object {
        if operation == "advertisers.get" && key == "advertiser_id" {
            query.append_pair("advertiser_ids", &json!([value]).to_string());
            query.append_pair(
                "fields",
                &json!(["advertiser_id", "name", "status", "timezone", "currency"]).to_string(),
            );
            continue;
        }
        let text = value
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| value.to_string());
        query.append_pair(key, &text);
    }
    if matches!(
        operation.as_str(),
        "campaigns.list" | "adgroups.list" | "ads.list" | "reports.integrated"
    ) {
        if !object.contains_key("page") {
            query.append_pair("page", &page.to_string());
        }
        if !object.contains_key("page_size") {
            query.append_pair("page_size", &page_size.to_string());
        }
    }
    let fields = match operation.as_str() {
        "campaigns.list" => Some(json!([
            "campaign_id",
            "campaign_name",
            "operation_status",
            "secondary_status",
            "create_time",
            "modify_time"
        ])),
        "adgroups.list" => Some(json!([
            "adgroup_id",
            "campaign_id",
            "adgroup_name",
            "operation_status",
            "secondary_status",
            "create_time",
            "modify_time"
        ])),
        "ads.list" => Some(json!([
            "ad_id",
            "adgroup_id",
            "campaign_id",
            "ad_name",
            "operation_status",
            "secondary_status",
            "create_time",
            "modify_time"
        ])),
        _ => None,
    };
    if let Some(fields) = fields {
        query.append_pair("fields", &fields.to_string());
    }
    if operation == "reports.integrated" {
        query.append_pair("report_type", "BASIC");
    }
    if let Some(secret) = app_secret {
        query.append_pair(
            "app_id",
            profile
                .app_id
                .as_deref()
                .ok_or(TikTokError::MissingCredential)?,
        );
        query.append_pair("secret", secret);
    }
    let query = query.finish();
    if !query.is_empty() {
        path.push('?');
        path.push_str(&query);
    }
    let secrets: Vec<&str> = app_secret.into_iter().collect();
    let request = TikTokRequest {
        method: http::Method::GET,
        path: &path,
        body: None,
        credential: token,
        additional_secrets: &secrets,
        mode: Mode::SafeRead,
    };
    let (mut data, request_id) = executor.execute(&request).await?;
    if operation == "advertisers.list" {
        let list = data
            .get_mut("list")
            .and_then(Value::as_array_mut)
            .ok_or_else(|| TikTokError::InvalidResponse("invalid advertiser list".into()))?;
        list.retain(|entry| {
            entry
                .get("advertiser_id")
                .and_then(Value::as_str)
                .is_some_and(|id| profile.advertiser_ids.iter().any(|allowed| allowed == id))
        });
    }
    if operation == "advertisers.get" {
        let requested = object
            .get("advertiser_id")
            .and_then(Value::as_str)
            .unwrap_or("");
        if !data
            .get("list")
            .and_then(Value::as_array)
            .is_some_and(|list| {
                list.iter().any(|entry| {
                    entry.get("advertiser_id").and_then(Value::as_str) == Some(requested)
                })
            })
        {
            return Err(TikTokError::InvalidResponse(
                "requested advertiser missing".into(),
            ));
        }
    }
    if matches!(
        operation.as_str(),
        "campaigns.list" | "adgroups.list" | "ads.list" | "reports.integrated"
    ) {
        let list = data
            .get("list")
            .and_then(Value::as_array)
            .ok_or_else(|| TikTokError::InvalidResponse("invalid page".into()))?;
        let info = data
            .get("page_info")
            .and_then(Value::as_object)
            .ok_or_else(|| TikTokError::InvalidResponse("invalid page".into()))?;
        if list.len() > page_size as usize
            || info.get("page").and_then(Value::as_u64) != Some(u64::from(page))
            || info.get("page_size").and_then(Value::as_u64) != Some(u64::from(page_size))
        {
            return Err(TikTokError::InvalidResponse("invalid page".into()));
        }
        let invalid_page = || TikTokError::InvalidResponse("invalid page total".into());
        let total_pages = info
            .get("total_page")
            .map(|v| {
                v.as_u64()
                    .filter(|n| *n <= 1_000_000)
                    .ok_or_else(invalid_page)
            })
            .transpose()?;
        if let Some(total) = info.get("total_number") {
            let n = total.as_u64().ok_or_else(invalid_page)?;
            let expected = n.div_ceil(u64::from(page_size));
            if expected > 1_000_000
                || total_pages.is_some_and(|v| v != expected && !(n == 0 && v == 1))
            {
                return Err(invalid_page());
            }
            if n == 0 {
                if page != 1 || !list.is_empty() {
                    return Err(invalid_page());
                }
            } else {
                let offset = (u64::from(page) - 1) * u64::from(page_size);
                if offset >= n || list.len() as u64 != (n - offset).min(u64::from(page_size)) {
                    return Err(invalid_page());
                }
            }
        } else if let Some(total) = total_pages
            && ((total == 0 && (page != 1 || !list.is_empty()))
                || (total != 0
                    && (u64::from(page) > total
                        || (u64::from(page) != total && list.len() != page_size as usize))))
        {
            return Err(invalid_page());
        }
    }
    let mut credentials = vec![token.as_str()];
    credentials.extend(app_secret);
    Ok(noko_plugin_tiktok_core::redact::scrub_envelope(
        &json!({"data":data,"request_id":request_id}),
        &credentials,
    )?)
}

#[cfg(test)]
mod option_value_tests {
    use super::*;

    #[tokio::test]
    async fn rejects_flag_shaped_values_before_loading_config() {
        for args in [
            vec!["config", "validate", "--config", "--help"],
            vec!["advertisers.list", "--config", "--other"],
        ] {
            let args = args.into_iter().map(str::to_owned).collect::<Vec<_>>();
            assert!(matches!(
                run(&args, &EnvMap::new()).await,
                Err(TikTokError::InvalidArgument(_))
            ));
        }
    }
}

#[cfg(test)]
mod tests;
