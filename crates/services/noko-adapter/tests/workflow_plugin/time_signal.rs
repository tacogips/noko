use super::*;

#[tokio::test]
async fn authorized_time_signal_handles_boundaries_and_rejects_invalid_inputs() {
    let f = Fixture::new();
    let stores = [&f.store];
    let ports = Ports;
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: &ports,
        builtins: &ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: noko_workflow::model::PluginId::new("noko/time-signal").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let mut req = request();
    req.input = json!({"scheduledAt":"2024-03-10T07:00:00.123Z", "timezone":"America/New_York"});
    let workflow = noko_workflow::model::WorkflowId::new("test").unwrap();
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: None,
    };
    let output = adapter
        .execute_for_workflow(&target, &req, authored, &workflow)
        .await
        .unwrap()
        .output;
    assert_eq!(output["payload"]["localTime"], "2024-03-10 03:00");
    assert_eq!(output["payload"]["scheduledAt"], "2024-03-10T07:00:00.123Z");
    assert_eq!(output["payload"]["intervalMinutes"], 5);
    assert_eq!(output["when"]["should_announce"], true);
    assert!(output["payload"].get("stepId").is_none());
    req.input["scheduledAt"] = json!("2024-03-10T07:01:01Z");
    assert_eq!(
        adapter
            .execute_authored(&target, &req, authored)
            .await
            .unwrap()
            .output["payload"]["shouldAnnounce"],
        false
    );
    assert!(
        adapter
            .execute_authored(
                &target,
                &req,
                PluginAuthoredContext {
                    version: Some("2"),
                    config: None
                }
            )
            .await
            .is_err()
    );
    req.input["timezone"] = json!("invalid/private");
    assert!(
        adapter
            .execute_authored(&target, &req, authored)
            .await
            .is_err()
    );
    req.input["timezone"] = json!("UTC");
    for value in [json!(0), json!(-1), json!("bad")] {
        let config = serde_json::Map::from_iter([("intervalMinutes".into(), value)]);
        assert!(
            adapter
                .execute_authored(
                    &target,
                    &req,
                    PluginAuthoredContext {
                        version: None,
                        config: Some(&config)
                    }
                )
                .await
                .is_err()
        );
    }
    let config = serde_json::Map::from_iter([("intervalMinutes".into(), json!("1"))]);
    req.input["scheduledAt"] = json!("2024-03-10T07:01:00Z");
    assert_eq!(
        adapter
            .execute_authored(
                &target,
                &req,
                PluginAuthoredContext {
                    version: None,
                    config: Some(&config)
                }
            )
            .await
            .unwrap()
            .output["payload"]["shouldAnnounce"],
        true
    );
    req.input["scheduledAt"] = json!("invalid");
    assert!(
        adapter
            .execute_authored(&target, &req, authored)
            .await
            .is_err()
    );
    req.input["scheduledAt"] = json!("2024-03-10T07:01:00Z");
    req.cancel.cancel();
    let error = adapter
        .execute_authored(&target, &req, authored)
        .await
        .unwrap_err();
    assert_eq!(error.0, "plugin invocation cancelled");
}
