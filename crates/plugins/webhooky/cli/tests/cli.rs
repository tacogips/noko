use noko_plugin_webhooky_cli::{EnvMap, run};

#[tokio::test]
async fn workflow_cannot_disable_replay() {
    let args = vec!["verify".into(), "--no-replay-check".into()];
    let env = EnvMap::from([("NOKO_PLUGIN_ID".into(), "plugin".into())]);
    assert_eq!(run(&args, &env).await, 2);
}

#[tokio::test]
async fn invalid_commands_are_usage_errors() {
    assert_eq!(run(&["missing".into()], &EnvMap::new()).await, 2);
    assert_eq!(run(&["dedupe-key".into()], &EnvMap::new()).await, 2);
    assert_eq!(run(&["stream".into()], &EnvMap::new()).await, 2);
}
