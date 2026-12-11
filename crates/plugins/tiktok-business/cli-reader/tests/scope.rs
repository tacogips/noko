use noko_plugin_tiktok_cli_reader::run;
use noko_tool_kit::EnvMap;
use serde_json::json;

#[tokio::test]
async fn catalog_contains_exactly_the_six_reader_operations() {
    let args = ["catalog", "show"].map(str::to_owned);
    let result = run(&args, &EnvMap::new()).await.unwrap();
    let mut operations = result["operations"].as_array().unwrap().clone();
    operations.sort_by(|a, b| a.as_str().cmp(&b.as_str()));
    assert_eq!(
        operations,
        json!([
            "adgroups.list",
            "ads.list",
            "advertisers.get",
            "advertisers.list",
            "campaigns.list",
            "reports.integrated"
        ])
        .as_array()
        .unwrap()
        .clone()
    );
}
