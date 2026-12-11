#![cfg(target_os = "macos")]

use noko_graphql::plugin::{HostPluginProvider, PluginPrincipal, PluginProvider};
use noko_plugin::{
    invocation::PluginInvocationRegistry,
    launcher::PluginLaunchHost,
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform, PluginId},
    registry::{PluginStore, PluginTrustTier},
};
use std::{
    collections::BTreeMap,
    fs,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    time::{SystemTime, UNIX_EPOCH},
};

struct Cleanup(std::path::PathBuf);
impl Drop for Cleanup {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[tokio::test]
async fn graphql_write_action_requires_owner_trust() {
    let root = std::path::PathBuf::from("/private/tmp").join(format!(
        "nk-plugtrust-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(root.join("plugin/bin")).unwrap();
    fs::create_dir_all(root.join("app/plugin")).unwrap();
    let root = root.canonicalize().unwrap();
    let _cleanup = Cleanup(root.clone());
    let executable = root.join("plugin/bin/run");
    fs::write(&executable, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(root.join("plugin").join(MANIFEST_FILE), "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n[[actions]]\nname = \"run\"\nexecutable = \"bin/run\"\nworkflow_ids = [\"noko/fixture-run\"]\nhost_scopes = [\"kv:write\"]\nsandbox = \"seatbelt\"\n").unwrap();
    let store = PluginStore::create(&root.join("registry")).unwrap();
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    PluginLifecycle::new(&store, &admission)
        .link(
            &root.join("plugin"),
            "2025-01-02T03:04:05Z".parse().unwrap(),
        )
        .unwrap();
    let _socket = UnixListener::bind(root.join("app/plugin/plugin-api.sock")).unwrap();
    let worker = root.join("worker");
    fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
    let provider = HostPluginProvider::new(
        vec![PluginStore::open(&root.join("registry")).unwrap()],
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap(),
        PluginInvocationRegistry::new(),
        PluginLaunchHost {
            app_root: root.join("app"),
            owner_home: root.clone(),
            worker_executable: worker,
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        },
    );
    assert!(
        provider
            .run(
                &PluginPrincipal::Host,
                "fixture",
                "run",
                "noko/fixture-run",
                &[]
            )
            .await
            .is_err()
    );
    PluginLifecycle::new(&store, &admission)
        .set_trust(&PluginId::parse("fixture").unwrap(), PluginTrustTier::Write)
        .unwrap();
    assert_eq!(
        provider
            .run(
                &PluginPrincipal::Host,
                "fixture",
                "run",
                "noko/fixture-run",
                &[]
            )
            .await
            .unwrap()
            .exit_code,
        0
    );
}
