//! Operator-only media tool admission at the composition boundary.
use super::Composition;
use noko_procrun::ProcessRunner;
use noko_sandbox::{
    ContainerInventory, ContainerRegistry, ContainerRegistryStore, ContainerSelection,
    ContainerTarget, HostPaths,
};
use noko_server::builtin_execution::{MediaToolGrant, MediaToolsConfig};
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;

const APPLE_REQUIRED: &str =
    "media tools require a Linux container engine until Apple Container admission";

/// Read only the operator's configuration and resolve an explicitly named profile.
pub(super) async fn media_tools(
    ctx: &Composition,
    inventory: &ContainerInventory,
    host: HostPaths,
) -> Option<MediaToolGrant> {
    match admit(
        ctx,
        inventory,
        host,
        cfg!(target_os = "macos"),
        &noko_procrun::SystemProcessRunner,
    )
    .await
    {
        Ok(grant) => grant,
        Err(error) => {
            eprintln!("media-tools-unavailable: {error}");
            None
        }
    }
}
async fn admit(
    ctx: &Composition,
    inventory: &ContainerInventory,
    host: HostPaths,
    macos: bool,
    runner: &dyn ProcessRunner,
) -> Result<Option<MediaToolGrant>, String> {
    let path = ctx.home.join(".noko/config.toml");
    match std::fs::symlink_metadata(&path) {
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    }
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes =
        noko_fsafe::read_private(&path, 1024 * 1024, &check).map_err(|error| error.to_string())?;
    let text = std::str::from_utf8(&bytes).map_err(|error| error.to_string())?;
    let value: toml::Value = toml::from_str(text).map_err(|e: toml::de::Error| e.to_string())?;
    let Some(media) = value.get("media") else {
        return Ok(None);
    };
    let media = media.as_table().ok_or("invalid media config table")?;
    let Some(tools) = media.get("tools") else {
        return Ok(None);
    };
    let config: MediaToolsConfig = tools
        .clone()
        .try_into()
        .map_err(|e: toml::de::Error| e.to_string())?;
    let apple = if macos {
        Some(
            super::apple::admission(ctx, runner, CancellationToken::new())
                .await
                .map_err(|e| e.to_string())?
                .ok_or(APPLE_REQUIRED)?,
        )
    } else {
        None
    };
    let registry = ContainerRegistry::load(&ctx.app_root).map_err(|e| e.to_string())?;
    let selection = ContainerSelection::Concrete(ContainerTarget::Profile {
        name: config.container.clone(),
        image: None,
        runner_path: None,
    });
    let apple_inventory;
    let inventory = if macos {
        let store = ContainerRegistryStore::open(&ctx.app_root).map_err(|e| e.to_string())?;
        apple_inventory = super::execution::container::inventory(
            ctx,
            &store,
            Some(&config.container),
            CancellationToken::new(),
        )
        .await;
        &apple_inventory
    } else {
        inventory
    };
    let resolved = registry
        .resolve(&selection, &ctx.env, inventory)
        .map_err(|e| e.to_string())?;
    let profile = match apple {
        Some(admission) => config.profile_with_apple_admission(resolved, admission),
        None => config.profile(resolved),
    }
    .map_err(|e| e.to_string())?;
    let profile = if profile.needs_cgroup_session_detection() {
        let mut command = noko_procrun::CommandSpec::new("/usr/bin/systemctl");
        command.args = vec!["--user".into(), "show-environment".into()];
        command.inherit_env = false;
        command.env = ctx
            .env
            .iter()
            .filter(|(key, _)| {
                matches!(
                    key.as_str(),
                    "HOME" | "XDG_RUNTIME_DIR" | "DBUS_SESSION_BUS_ADDRESS"
                )
            })
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        command.deadline = std::time::SystemTime::now()
            .checked_add(std::time::Duration::from_secs(5))
            .map(Into::into);
        let available = runner
            .run(command, CancellationToken::new())
            .await
            .is_ok_and(|result| result.exit_code == 0 && !result.signaled && !result.truncated);
        profile.with_systemd_user_session(available)
    } else {
        profile
    };
    Ok(Some(MediaToolGrant {
        profile,
        host,
        ffmpeg: PathBuf::from("/usr/bin/ffmpeg"),
        ffprobe: PathBuf::from("/usr/bin/ffprobe"),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn macos_media_uses_admitted_apple_container() {
        use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
        use std::{
            future::Future,
            os::unix::fs::{MetadataExt, PermissionsExt},
            pin::Pin,
            sync::Mutex,
            time::{Duration, SystemTime},
        };
        #[derive(Default)]
        struct Fake(Mutex<Vec<Vec<String>>>, Mutex<String>);
        impl ProcessRunner for Fake {
            fn run<'a>(
                &'a self,
                spec: CommandSpec,
                _: CancellationToken,
            ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>>
            {
                Box::pin(async move {
                    let args = spec.args;
                    let mut result = RunResult::default();
                    let digest = format!("sha256:{}", "a".repeat(64));
                    match args[0].as_str() {
                        "--version" => result.stdout = b"container CLI version 9.9.9 (build: release)\n".to_vec(),
                        "image" => result.stdout = serde_json::to_vec(&serde_json::json!([{ "configuration": { "name": "local/media:latest", "descriptor": { "digest": digest } } }])).unwrap(),
                        "create" => *self.1.lock().unwrap() = args[2].clone(),
                        "inspect" => result.stdout = serde_json::to_vec(&serde_json::json!([{ "id": *self.1.lock().unwrap(), "configuration": {"networks": [], "image": {"descriptor": {"digest": digest}}, "readOnly": true, "initProcess": {"user": {"raw": {"userString": "65534:65534"}}}}, "status": {"networks": []}}])).unwrap(),
                        _ => {}
                    }
                    self.0.lock().unwrap().push(args);
                    Ok(result)
                })
            }
        }
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for name in ["home", "app", "libexec", "input"] {
            std::fs::create_dir(root.join(name)).unwrap();
        }
        std::fs::create_dir(root.join("libexec/container-plugins")).unwrap();
        let cli = root.join("libexec/container");
        std::fs::copy("/usr/bin/true", &cli).unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(root.join("input"), std::fs::Permissions::from_mode(0o711))
            .unwrap();
        std::fs::create_dir(root.join("home/.noko")).unwrap();
        noko_fsafe::write_private(&root.join("home/.noko/config.toml"), format!("[media.tools]\ncontainer='media'\n[sandbox.apple_container]\nenabled=true\ncli_path={:?}\nallowed_versions=['9.9.9']\ntrust_admin_group=true\n", cli.to_str().unwrap()).as_bytes()).unwrap();
        noko_fsafe::write_private(
            &root.join("app/containers.toml"),
            format!(
                "[profiles.media]\nruntime='apple-container'\nimage='sha256:{}'\nrunnerPath={:?}\n",
                "a".repeat(64),
                cli.to_str().unwrap()
            )
            .as_bytes(),
        )
        .unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: root.join("home"),
            cwd: root.clone(),
            app_root: root.join("app"),
            executable: root.join("noko"),
        };
        let runner = Fake::default();
        let host = host_paths(&ctx);
        let grant = admit(
            &ctx,
            &ContainerInventory::default(),
            host.clone(),
            true,
            &runner,
        )
        .await
        .unwrap()
        .unwrap();
        assert!(grant.profile.is_apple_admitted());
        let input = root.join("input");
        let metadata = std::fs::metadata(&input).unwrap();
        let invocation = noko_sandbox::ToolInvocation {
            program: "/usr/bin/ffmpeg".into(),
            args: vec!["-version".into()],
            read_only_files: vec![(
                (
                    input,
                    noko_fsafe::Identity {
                        dev: metadata.dev(),
                        ino: metadata.ino(),
                    },
                ),
                "/input/media".into(),
            )],
            stdout_limit: 4096,
            stderr_limit: 4096,
            deadline: SystemTime::now() + Duration::from_secs(30),
        };
        noko_sandbox::run_tool_container(
            &grant.profile,
            &host,
            invocation,
            &runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let calls = runner.0.lock().unwrap();
        assert!(calls.iter().any(|args| args[0] == "--version"));
        let create = calls.iter().find(|args| args[0] == "create").unwrap();
        assert!(create.windows(2).any(|args| args == ["--network", "none"]));
        assert!(
            create
                .windows(2)
                .any(|args| args == ["--", "local/media:latest"])
        );
        assert!(calls.iter().any(|args| args[0] == "start"));
    }
    #[tokio::test]
    async fn media_tools_fail_closed_on_macos() {
        let temp = tempfile::tempdir().unwrap();
        let config_dir = temp.path().join(".noko");
        std::fs::create_dir(&config_dir).unwrap();
        noko_fsafe::write_private(
            &config_dir.join("config.toml"),
            b"[media.tools]\ncontainer='media'\n",
        )
        .unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: temp.path().to_path_buf(),
            cwd: PathBuf::from("/"),
            app_root: PathBuf::from("/nonexistent"),
            executable: PathBuf::from("/nonexistent"),
        };
        let host = HostPaths {
            app_root: ctx.app_root.clone(),
            owner_home: ctx.home.clone(),
            state_dir: ctx.home.clone(),
        };
        let error = match admit(
            &ctx,
            &ContainerInventory::default(),
            host,
            true,
            &noko_procrun::SystemProcessRunner,
        )
        .await
        {
            Err(error) => error,
            Ok(_) => panic!("macOS must fail closed"),
        };
        assert_eq!(error, APPLE_REQUIRED);
        std::fs::remove_file(config_dir.join("config.toml")).unwrap();
        assert!(
            admit(
                &ctx,
                &ContainerInventory::default(),
                host_paths(&ctx),
                true,
                &noko_procrun::SystemProcessRunner
            )
            .await
            .unwrap()
            .is_none()
        );
    }

    #[tokio::test]
    async fn malformed_media_tools_are_rejected_before_apple_admission() {
        let temp = tempfile::tempdir().unwrap();
        let config_dir = temp.path().join(".noko");
        std::fs::create_dir(&config_dir).unwrap();
        noko_fsafe::write_private(&config_dir.join("config.toml"), b"[media.tools]\n").unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: temp.path().to_path_buf(),
            cwd: temp.path().to_path_buf(),
            app_root: temp.path().join("must-not-be-created"),
            executable: PathBuf::new(),
        };
        let error = match admit(
            &ctx,
            &ContainerInventory::default(),
            host_paths(&ctx),
            true,
            &noko_procrun::SystemProcessRunner,
        )
        .await
        {
            Err(error) => error,
            Ok(_) => panic!("malformed media configuration was accepted"),
        };
        assert!(error.contains("container"), "{error}");
        assert!(!ctx.app_root.exists());
    }

    fn host_paths(ctx: &Composition) -> HostPaths {
        HostPaths {
            app_root: ctx.app_root.clone(),
            owner_home: ctx.home.clone(),
            state_dir: ctx.home.clone(),
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn rejects_config_with_public_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join(".noko");
        std::fs::create_dir(&dir).unwrap();
        let path = dir.join("config.toml");
        std::fs::write(&path, "[media.tools]\n").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: temp.path().to_path_buf(),
            cwd: temp.path().to_path_buf(),
            app_root: temp.path().to_path_buf(),
            executable: PathBuf::new(),
        };
        assert!(
            admit(
                &ctx,
                &ContainerInventory::default(),
                host_paths(&ctx),
                false,
                &noko_procrun::SystemProcessRunner
            )
            .await
            .is_err()
        );
    }
}
