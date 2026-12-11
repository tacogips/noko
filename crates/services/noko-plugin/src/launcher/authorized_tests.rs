use super::*;
use crate::{
    manifest::{MANIFEST_FILE, Platform},
    registry::PluginStore,
    resolution::{PluginResolver, ResolvedWorkflowAction},
};
use std::{
    fs,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    sync::atomic::{AtomicBool, Ordering},
};

#[tokio::test]
#[cfg_attr(target_os = "linux", ignore = "requires a configured Bubblewrap guest")]
async fn manifest_changed_after_preparation_is_rejected_before_spawn() {
    assert_revalidation_after_prepare(false, false).await;
}

#[tokio::test]
#[cfg_attr(target_os = "linux", ignore = "requires a configured Bubblewrap guest")]
async fn executable_changed_after_preparation_is_rejected_before_spawn() {
    assert_revalidation_after_prepare(true, false).await;
}

#[tokio::test]
#[cfg_attr(target_os = "linux", ignore = "requires a configured Bubblewrap guest")]
async fn cli_executable_changed_after_preparation_is_rejected_before_spawn() {
    assert_revalidation_after_prepare(true, true).await;
}

async fn assert_revalidation_after_prepare(swap_executable: bool, cli: bool) {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let base = temp.path().canonicalize().unwrap();
    let app = base.join("app");
    let owner = base.join("owner");
    let root = base.join("source");
    fs::create_dir_all(app.join("plugin")).unwrap();
    fs::create_dir(&owner).unwrap();
    fs::create_dir_all(root.join("bin")).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let worker = base.join("noko");
    fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
    let executable = root.join("bin/run");
    fs::write(
        &executable,
        "#!/bin/sh\nprintf spawned > \"$NOKO_PLUGIN_STATE_DIR/started\"\n",
    )
    .unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let manifest = root.join(MANIFEST_FILE);
    fs::write(&manifest, "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n[[actions]]\nname = \"run\"\nexecutable = \"bin/run\"\nworkflow_ids = [\"noko/fixture-run\"]\n").unwrap();
    let store = PluginStore::create(&base.join("private")).unwrap();
    #[cfg(target_os = "macos")]
    let platform = Platform::DarwinArm64;
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    let platform = Platform::LinuxX64;
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    let platform = Platform::LinuxArm64;
    let admission = PluginAdmission::new(platform, "1.0.0".parse().unwrap(), None).unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let stores = [&store];
    let resolved = match PluginResolver::new(&stores, &admission)
        .resolve("noko/fixture-run")
        .unwrap()
    {
        ResolvedWorkflowAction::External(action) => action,
        _ => panic!("expected action"),
    };
    let digest = record.manifest_digest().to_string();
    let target = AuthorizedAction {
        workflow: resolved.workflow_id(),
        plugin: resolved.plugin_id(),
        action: resolved.action_name(),
        version: "1.0.0",
        manifest_digest: &digest,
        executable: resolved.pinned_executable(),
        resolved: &resolved,
    };
    let host = PluginLaunchHost {
        app_root: app,
        owner_home: owner,
        worker_executable: worker,
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let registry = PluginInvocationRegistry::new();
    let called = AtomicBool::new(false);
    let mutate = || {
        called.store(true, Ordering::SeqCst);
        if swap_executable {
            let replacement = root.join("bin/replacement");
            fs::write(
                &replacement,
                "#!/bin/sh\nprintf swapped > \"$NOKO_PLUGIN_STATE_DIR/swapped\"\n",
            )
            .unwrap();
            fs::set_permissions(&replacement, fs::Permissions::from_mode(0o700)).unwrap();
            fs::rename(replacement, &executable).unwrap();
        } else {
            fs::write(&manifest, "changed").unwrap();
        }
    };
    let mut launcher = PluginLauncher::new(&registry, &stores, &admission, &host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    launcher.after_prepare = Some(&mutate);
    let error = if cli {
        launcher
            .run_cli_action(
                &target,
                CommandLaunchOptions {
                    arguments: &[],
                    timeout: Duration::from_secs(5),
                    stdin: Vec::new(),
                    stdin_stream: None,
                    output: None,
                    cwd: None,
                },
                CancellationToken::new(),
            )
            .await
            .err()
    } else {
        launcher
            .run_authorized_action(
                &target,
                PluginLaunchOptions::isolated(Duration::from_secs(5)),
                CancellationToken::new(),
            )
            .await
            .err()
    };
    assert!(
        called.load(Ordering::SeqCst),
        "manifest mutation hook did not run after the Seatbelt preparation: {error:?}"
    );
    assert_eq!(error, Some(PluginLaunchError::EntryUnavailable));
    assert!(!store.paths(record.id()).state.join("started").exists());
    assert!(!store.paths(record.id()).state.join("swapped").exists());
}
