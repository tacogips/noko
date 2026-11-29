use noko_work::placement::resolver::{Host, PlacementError, Requirement, resolve};
use std::collections::BTreeSet;

fn host(id: &str, capacity: Option<usize>, at: i64) -> Host {
    Host {
        host_id: id.into(),
        observed_at_ms: at,
        capacity,
        traits: BTreeSet::from(["linux".into()]),
        plugins: BTreeSet::from(["plugin".into()]),
        backends: BTreeSet::from(["backend".into()]),
    }
}
fn req(id: &str) -> Requirement {
    Requirement {
        id: id.into(),
        required_traits: BTreeSet::from(["linux".into()]),
        plugin: Some("plugin".into()),
        backend: Some("backend".into()),
    }
}
#[test]
fn local_then_sorted_workers_and_capacity() {
    let local = host("local", None, 100);
    let workers = [
        host("z", Some(1), 100),
        host("a", Some(1), 100),
        host("a", Some(9), 100),
        host("local", Some(9), 100),
    ];
    let result = resolve(&local, &workers, &[req("1"), req("2"), req("3")], 100, 10).unwrap();
    assert_eq!(
        result
            .iter()
            .map(|assignment| assignment.host_id.as_str())
            .collect::<Vec<_>>(),
        ["local", "a", "z"]
    );
    assert!(matches!(
        resolve(
            &local,
            &workers,
            &[req("1"), req("2"), req("3"), req("4")],
            100,
            10
        ),
        Err(PlacementError::HostTraitsUnavailable(_))
    ));
}
#[test]
fn stale_and_future_hosts_are_not_used() {
    assert!(resolve(&host("local", Some(1), 90), &[], &[req("x")], 100, 10).is_err());
    assert!(resolve(&host("local", Some(1), 101), &[], &[req("x")], 100, 10).is_err());
    let mut local = host("local", None, 100);
    local.plugins.clear();
    assert!(matches!(
        resolve(&local, &[], &[req("x")], 100, 10),
        Err(PlacementError::PluginExecutableUnavailable(_))
    ));
}
