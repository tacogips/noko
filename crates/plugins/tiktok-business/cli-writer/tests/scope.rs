use noko_plugin_tiktok_cli_writer::run;
use noko_plugin_tiktok_core::error::TikTokError;
use noko_tool_kit::EnvMap;
use proptest::{prelude::*, test_runner::TestRunner};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

#[tokio::test]
async fn catalog_contains_exactly_the_three_writer_operations() {
    let args = ["catalog", "show"].map(str::to_owned);
    let result = run(&args, &EnvMap::new()).await.unwrap();
    let mut operations = result["operations"].as_array().unwrap().clone();
    operations.sort_by(|a, b| a.as_str().cmp(&b.as_str()));
    assert_eq!(
        operations,
        json!([
            "adgroups.status.update",
            "ads.status.update",
            "campaigns.status.update"
        ])
        .as_array()
        .unwrap()
        .clone()
    );
}

#[test]
fn other_writer_operations_are_rejected_before_credentials() {
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("profiles.json");
    std::fs::write(&config, r#"{"schemaVersion":1,"profiles":[{"id":"test","capability":"writer","apiVersion":"v1.3","accessTokenEnvironmentVariable":"TEST_TOKEN","advertiserIds":["123"],"operations":["campaigns.status.update","adgroups.status.update","ads.status.update"]}]}"#).unwrap();
    std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let mut env = EnvMap::new();
    env.insert(
        "NOKO_TIKTOK_BUSINESS_CONFIG".into(),
        config.to_string_lossy().into_owned(),
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let invoke = |operation: &str| {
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
        runtime.block_on(run(&args, &env))
    };
    for operation in [
        "campaigns.status.update",
        "adgroups.status.update",
        "ads.status.update",
    ] {
        assert!(matches!(
            invoke(operation),
            Err(TikTokError::MissingCredential)
        ));
    }
    for operation in [
        "campaigns.create",
        "adgroups.delete",
        "ads.update",
        "advertisers.list",
        "reports.integrated",
        "",
    ] {
        assert!(
            matches!(
                invoke(operation),
                Err(TikTokError::UnauthorizedOperation(_))
            ),
            "{operation:?}"
        );
    }
    TestRunner::default()
        .run(&".{0,80}", |operation| {
            prop_assume!(
                ![
                    "campaigns.status.update",
                    "adgroups.status.update",
                    "ads.status.update"
                ]
                .contains(&operation.as_str())
            );
            prop_assert!(matches!(
                invoke(&operation),
                Err(TikTokError::UnauthorizedOperation(_))
            ));
            Ok(())
        })
        .unwrap();
}
