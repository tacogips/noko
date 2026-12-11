use noko_parity::{
    CaseId, Netguard, ParityCase, PinnedProduct, ProductRunner, Step, runner::ChildProductRunner,
    sandbox::IsolatedHome,
};
use std::{fs, path::PathBuf};

#[test]
fn retries_whole_case_when_first_named_port_is_taken() {
    let temp = IsolatedHome::new(false).unwrap();
    let marker = temp.path("marker");
    let product = PinnedProduct {
        name: "fake".into(),
        version: "1".into(),
        source_rev: "test".into(),
        inventory_rev: "test".into(),
        binary_path: PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/fake-product.sh"),
        sha256: "test".into(),
        platform: "test".into(),
    };
    let case = ParityCase {
        id: CaseId("retry".into()),
        products: vec!["fake".into()],
        netguard: Netguard::Proxy,
        fixture: None,
        private_fixture_dirs: vec![],
        env: Default::default(),
        ports: vec!["api".into()],
        agent_script: None,
        expected_noko: None,
        steps: vec![Step::DaemonStart {
            env: Default::default(),
            args: vec![
                "daemon-race".into(),
                "${port:api}".into(),
                marker.to_string_lossy().into_owned(),
            ],
            timeout_ms: 2000,
            ready_file: None,
            port: None,
            ready_port: Some("${port:api}".into()),
        }],
        companions: vec![],
        mocks: vec![],
        http_mocks: vec![],
        normalize: vec![],
        compare: vec![],
    };
    let mut runner = ChildProductRunner::new(temp.path("logs"));
    runner.real_home = Some(temp.path("home"));
    let evidence = runner.run_case(&product, &case).unwrap();
    assert_eq!(evidence.steps.len(), 1);
    let dir = temp.path("logs/fake/retry/attempts");
    let first: serde_json::Value =
        serde_json::from_slice(&fs::read(dir.join("1/evidence.json")).unwrap()).unwrap();
    assert!(
        first["steps"][0]["stderr"]
            .as_str()
            .unwrap()
            .contains("Address already in use")
    );
    let ports = fs::read_to_string(&marker).unwrap();
    let ports: Vec<_> = ports.lines().collect();
    assert_eq!(ports.len(), 2);
    assert_ne!(ports[0], ports[1], "retry must allocate a fresh port");
    assert!(dir.join("1/failure.json").is_file());
    assert!(dir.join("2/evidence.json").is_file());
    assert!(!temp.path("logs/fake/retry/failure.json").exists());
}
