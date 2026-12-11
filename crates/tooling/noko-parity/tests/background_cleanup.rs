use noko_parity::{
    CaseId, Netguard, ParityCase, PinnedProduct, ProductRunner, Step, runner::ChildProductRunner,
    sandbox::IsolatedHome,
};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn outstanding_background_output_survives_later_timeout_and_success() {
    for mode in ["later_timeout", "signal_timeout", "success"] {
        let temp = IsolatedHome::new(false).unwrap();
        let script = temp.path("project/product.sh");
        fs::write(
            &script,
            "#!/bin/sh\nif [ \"$1\" = ready ]; then\n  while [ ! -f background-ready ]; do sleep 0.01; done\n  exit 0\nfi\nprintf 'background-output\\n'\ntouch background-ready\nsleep 20\n",
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        let product = PinnedProduct {
            name: "fake".into(),
            version: "1".into(),
            source_rev: "test".into(),
            inventory_rev: "test".into(),
            binary_path: script,
            sha256: "test".into(),
            platform: "test".into(),
        };
        let mut steps = vec![Step::CliStart {
            handle: "job".into(),
            args: vec![],
            env: Default::default(),
        }];
        steps.push(Step::Cli {
            args: vec!["ready".into()],
            timeout_ms: 10_000,
            env: Default::default(),
        });
        if mode == "later_timeout" {
            steps.push(Step::Cli {
                args: vec![],
                timeout_ms: 200,
                env: Default::default(),
            });
        } else if mode == "signal_timeout" {
            steps.push(Step::CliSignal {
                handle: "job".into(),
                signal: "TERM".into(),
                timeout_ms: 0,
                ready_file: None,
            });
        }
        let scenario = ParityCase {
            id: CaseId("background".into()),
            products: vec!["fake".into()],
            netguard: Netguard::Proxy,
            fixture: None,
            private_fixture_dirs: vec![],
            env: Default::default(),
            ports: vec![],
            agent_script: None,
            expected_noko: None,
            steps,
            companions: vec![],
            mocks: vec![],
            http_mocks: vec![],
            normalize: vec![],
            compare: vec![],
        };
        let mut runner = ChildProductRunner::new(temp.path("logs"));
        runner.real_home = Some(temp.path("home"));
        let result = runner.run_case(&product, &scenario);
        assert_eq!(result.is_err(), mode != "success");
        let evidence: serde_json::Value = serde_json::from_slice(
            &fs::read(temp.path("logs/fake/background/evidence.json")).unwrap(),
        )
        .unwrap();
        let background = evidence["steps"]
            .as_array()
            .unwrap()
            .iter()
            .find(|step| step["background_handle"] == "job")
            .unwrap();
        assert!(
            background["stdout"]
                .as_str()
                .unwrap()
                .contains("background-output")
        );
        assert_eq!(background["exit_class"], "signaled");
    }
}
