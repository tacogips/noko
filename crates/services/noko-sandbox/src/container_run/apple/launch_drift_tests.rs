use crate as noko_sandbox;

include!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/tests/apple_container_admission.rs"
));

#[tokio::test]
async fn apple_projection_source_drift_after_staging_prevents_run() {
    use noko_sandbox::plugin_projection::{PluginExecutable, PluginProjectionPolicy};
    use std::{collections::BTreeSet, os::unix::fs::PermissionsExt, path::Path};

    let mut fixture = AdmittedFixture::new().await;
    let source = fixture._temp.path().join("noko-projected");
    std::fs::write(&source, b"original executable").unwrap();
    std::fs::set_permissions(&source, std::fs::Permissions::from_mode(0o755)).unwrap();
    let names = BTreeSet::from(["noko-projected".to_owned()]);
    let policy = PluginProjectionPolicy {
        environment_allow: names.clone(),
        node_allow: names,
        environment_deny: BTreeSet::new(),
        node_deny: BTreeSet::new(),
        max_tier: 1,
    };
    fixture.admission = fixture
        .admission
        .with_plugin_projection(
            &policy,
            &[PluginExecutable {
                name: "noko-projected".into(),
                path: source.clone(),
                tier: 1,
            }],
            Path::new("/noko-plugin-bin"),
        )
        .unwrap();
    let stages = fixture.host.app_root.join("sandbox/apple-custody/stages");
    super::launch::PRE_LAUNCH_TEST_HOOK.with(|slot| {
        *slot.borrow_mut() = Some(Box::new(move || {
            let staged = std::fs::read_dir(&stages).unwrap().any(|entry| {
                entry
                    .unwrap()
                    .path()
                    .join("plugin-bin/noko-projected")
                    .is_file()
            });
            assert!(staged, "the plugin must already be staged");
            let replacement = source.with_extension("replacement");
            std::fs::write(&replacement, b"replacement executable").unwrap();
            std::fs::set_permissions(&replacement, std::fs::Permissions::from_mode(0o755)).unwrap();
            std::fs::rename(replacement, source).unwrap();
        }));
    });
    let runner = preflight_runner();
    let error = fixture.launch(&runner).await;
    assert_eq!(error.exit_code(), 125);
    assert!(error.to_string().contains("changed before launch"));
    assert!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .all(|command| command.args.first().is_none_or(|arg| arg != "run"))
    );
}
