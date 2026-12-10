#![forbid(unsafe_code)]

use noko_plugin_tiktok_core::{
    error::TikTokError,
    http::{TikTokExecutor, TikTokRequest},
    retry::Mode,
};
use noko_plugin_tiktok_write::{StatusUpdate, WritePolicy, prepare_update};
use noko_tool_kit::EnvMap;
use serde_json::{Value, json};

/// Authorize and execute exactly one status change.
pub async fn run(args: &[String], env: &EnvMap) -> Result<Value, TikTokError> {
    run_with_executor(args, env, &TikTokExecutor::default()).await
}

/// Authorize and execute using the supplied transport.
pub async fn run_with_executor(
    args: &[String],
    env: &EnvMap,
    executor: &TikTokExecutor,
) -> Result<Value, TikTokError> {
    if args.first().is_some_and(|v| v == "catalog")
        && args.get(1).is_some_and(|v| v == "show")
        && args.len() == 2
    {
        return Ok(
            json!({"operations": ["campaigns.status.update", "adgroups.status.update", "ads.status.update"]}),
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
    let multi = args.len() >= 3 && args[1] == "status" && args[2] == "update";
    let operation = if multi {
        format!("{}.status.update", args[0])
    } else {
        args.first().cloned().unwrap_or_default()
    };
    let start = if multi {
        3
    } else {
        usize::from(!args.is_empty())
    };
    let mut flags = std::collections::BTreeMap::new();
    let (pairs, remainder) = args[start..].as_chunks::<2>();
    for pair in pairs {
        if !matches!(
            pair[0].as_str(),
            "--config"
                | "--profile"
                | "--advertiser-id"
                | "--resource-id"
                | "--resource-family"
                | "--status"
                | "--confirm-status"
        ) || pair[1].starts_with("--")
            || flags.insert(pair[0].as_str(), pair[1].as_str()).is_some()
        {
            return Err(TikTokError::InvalidArgument("invalid writer option".into()));
        }
    }
    if !remainder.is_empty() {
        return Err(TikTokError::InvalidArgument(
            "missing writer option value".into(),
        ));
    }
    let get = |key| flags.get(key).copied().unwrap_or("");
    let config_path = noko_plugin_tiktok_core::profile::config_path(
        flags.get("--config").map(std::path::Path::new),
        env,
    )?;
    let config = noko_plugin_tiktok_core::profile::load(&config_path)?;
    let profile = config.select(get("--profile"), "writer")?;
    let policy = WritePolicy {
        capability: true,
        operations: &profile.operations,
        advertisers: &profile.advertiser_ids,
    };
    let request = StatusUpdate {
        operation: &operation,
        advertiser: get("--advertiser-id"),
        resource_id: get("--resource-id"),
        resource_family: get("--resource-family"),
        status: get("--status"),
        confirm_status: flags.get("--confirm-status").copied(),
    };
    let (path, payload) = prepare_update(&policy, &request)?;
    let token = env
        .get(&profile.access_token_environment_variable)
        .filter(|s| !s.is_empty())
        .ok_or(TikTokError::MissingCredential)?;
    let request = TikTokRequest {
        method: http::Method::POST,
        path,
        body: Some(payload),
        credential: token,
        additional_secrets: &[],
        mode: Mode::Write,
    };
    let (data, request_id) = executor.execute(&request).await?;
    let credentials = [token.as_str()];
    Ok(noko_plugin_tiktok_core::redact::scrub_envelope(
        &json!({"data":data,"request_id":request_id}),
        &credentials,
    )?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn rejects_flag_shaped_values_before_loading_config() {
        for args in [
            vec!["config", "validate", "--config", "--help"],
            vec!["campaigns.status.update", "--config", "--other"],
        ] {
            let args = args.into_iter().map(str::to_owned).collect::<Vec<_>>();
            assert!(matches!(
                run(&args, &EnvMap::new()).await,
                Err(TikTokError::InvalidArgument(_))
            ));
        }
    }
    #[tokio::test]
    async fn writer_dispatches_authorized_status_updates_over_loopback() {
        use std::os::unix::fs::PermissionsExt;
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{body_json, header, method, path},
        };

        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("profiles.json");
        std::fs::write(&config, r#"{"schemaVersion":1,"profiles":[{"id":"test","capability":"writer","apiVersion":"v1.3","accessTokenEnvironmentVariable":"TIKTOK_TEST_TOKEN","advertiserIds":["123"],"operations":["campaigns.status.update","adgroups.status.update","ads.status.update"]}]}"#).unwrap();
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
        let mut env = EnvMap::new();
        env.insert(
            "TIKTOK_BUSINESS_GATEWAY_CONFIG".into(),
            config.to_string_lossy().into_owned(),
        );
        env.insert("TIKTOK_TEST_TOKEN".into(), "synthetic-token".into());
        let executor = TikTokExecutor::loopback_for_testing(&format!("{}/", server.uri())).unwrap();
        for (operation, endpoint, payload) in [
            (
                "campaigns.status.update",
                "/campaign/status/update/",
                json!({"advertiser_id":"123","operation_status":"ENABLE","campaign_ids":["456"]}),
            ),
            (
                "adgroups.status.update",
                "/adgroup/status/update/",
                json!({"advertiser_id":"123","operation_status":"ENABLE","adgroup_ids":["456"],"allow_partial_success":false}),
            ),
            (
                "ads.status.update",
                "/ad/status/update/",
                json!({"advertiser_id":"123","operation_status":"ENABLE","ad_ids":["456"]}),
            ),
        ] {
            Mock::given(method("POST"))
                .and(path(endpoint))
                .and(header("access-token", "synthetic-token"))
                .and(header("content-type", "application/json"))
                .and(body_json(payload))
                .respond_with(ResponseTemplate::new(200).set_body_json(
                    json!({"code":0,"data":{"updated":1},"request_id":"synthetic-request"}),
                ))
                .expect(1)
                .mount(&server)
                .await;
            let args = [
                operation,
                "--profile",
                "test",
                "--advertiser-id",
                "123",
                "--resource-id",
                "456",
                "--resource-family",
                "MANUAL",
                "--status",
                "ENABLE",
                "--confirm-status",
                "ENABLE",
            ]
            .map(str::to_owned);
            assert_eq!(
                run_with_executor(&args, &env, &executor).await.unwrap(),
                json!({"data":{"updated":1},"request_id":"synthetic-request"})
            );
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 3);
    }

    #[tokio::test]
    async fn confirmation_and_family_rejected_before_credentials() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("profiles.json");
        std::fs::write(&config, r#"{"schemaVersion":1,"profiles":[{"id":"test","capability":"writer","apiVersion":"v1.3","accessTokenEnvironmentVariable":"TIKTOK_TEST_TOKEN","advertiserIds":["123"],"operations":["ads.status.update"]}]}"#).unwrap();
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
        let mut env = EnvMap::new();
        env.insert(
            "TIKTOK_BUSINESS_GATEWAY_CONFIG".into(),
            config.to_string_lossy().into_owned(),
        );
        let args = [
            "ads.status.update",
            "--profile",
            "test",
            "--advertiser-id",
            "123",
            "--resource-id",
            "123",
            "--resource-family",
            "MANUAL",
            "--status",
            "ENABLE",
        ]
        .map(str::to_owned);
        assert!(matches!(
            run(&args, &env).await,
            Err(TikTokError::InvalidArgument(_))
        ));
        let mut mismatch = args.to_vec();
        mismatch.extend(["--confirm-status".into(), "DISABLE".into()]);
        assert!(matches!(
            run(&mismatch, &env).await,
            Err(TikTokError::InvalidArgument(_))
        ));
        mismatch[8] = "AUTOMATIC".into();
        assert!(matches!(
            run(&mismatch, &env).await,
            Err(TikTokError::UnauthorizedOperation(_))
        ));
    }
}
