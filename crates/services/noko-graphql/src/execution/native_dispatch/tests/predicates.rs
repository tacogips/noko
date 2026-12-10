//! The wrappers around a launch driver forward its route predicates, which
//! decide whether a step of a calling run executes under the claim.
use super::*;

#[test]
fn capped_and_witness_drivers_forward_route_predicates() {
    use std::os::unix::fs::PermissionsExt;
    let source = workflow(json!({"id":"test",
        "nodes":[{"id":"n","kind":"projection"},{"id":"m","kind":"projection"}],
        "steps":[{"id":"s","nodeId":"n","transitions":[{"toStepId":"t"}]},
            {"id":"t","nodeId":"m"}]}));
    let [step, monitored_only] = [0, 1].map(|index| ValidatedStep {
        step: source.definition.authored().steps.as_ref().unwrap()[index].clone(),
        plugin_target: None,
        agent_model: None,
    });
    // `n` is a native route of the monitored table below; `m` is not.
    let routes: Arc<dyn StepExecutionDriver> = Arc::new(NativeMonitoredRoutes {
        nodes: [NodeId::new("n").unwrap()].into(),
        base: Arc::new(Unused),
        native: MonitoredDriver {
            nodes: Default::default(),
            clock: Arc::new(SystemClock),
            receipt: Arc::new(Unused),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Unused),
        },
    });
    let mut dispatch = BaseFactory(routes)
        .driver(&source, &NodePayloads::new())
        .unwrap();
    let root = std::env::temp_dir().join(format!("noko-predicates-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
    );
    // Monitored but not native: tells the two forwarded predicates apart.
    dispatch
        .nodes
        .insert(NodeId::new("m").unwrap(), DispatchNode::Monitored);
    for monitored in [false, true] {
        if monitored {
            dispatch
                .nodes
                .insert(NodeId::new("n").unwrap(), DispatchNode::Monitored);
        }
        let capped = super::super::super::launch::launch_overrides::CappedDriver {
            inner: &dispatch,
            cap: 1,
        };
        let witness = super::super::super::route_witness::WitnessDriver {
            driver: &dispatch,
            external_callees: None,
            registration: None,
            factory: &Unused,
            store: &store,
            owner: "test",
            gather: None,
            fanout_cap: None,
            limits: Default::default(),
        };
        for driver in [
            &capped as &dyn StepExecutionDriver,
            &witness as &dyn StepExecutionDriver,
        ] {
            assert_eq!(driver.is_monitored_route(&step), monitored);
            assert_eq!(driver.is_native_route(&step), monitored);
            assert!(driver.is_monitored_route(&monitored_only));
            assert!(!driver.is_native_route(&monitored_only));
        }
    }
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}
