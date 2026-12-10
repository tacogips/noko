//! Operator configuration for Apple Container admission.
use super::Composition;
use noko_procrun::ProcessRunner;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
#[derive(Debug, thiserror::Error)]
pub(super) enum AppleConfigError {
    #[error("invalid Apple Container configuration")]
    Malformed,
    #[error("Apple Container verification failed")]
    Verification(#[source] noko_sandbox::AppleAdmissionError),
}

/// The CLI that admission verifies: the only Apple Container runner a launch
/// accepts. `None` when the operator has not enabled Apple Container.
#[cfg(not(target_os = "macos"))]
pub(super) fn configured_cli_path(
    _ctx: &Composition,
) -> Result<Option<std::path::PathBuf>, AppleConfigError> {
    Ok(None)
}

/// The CLI that admission verifies: the only Apple Container runner a launch
/// accepts. `None` when the operator has not enabled Apple Container.
#[cfg(target_os = "macos")]
pub(super) fn configured_cli_path(
    ctx: &Composition,
) -> Result<Option<std::path::PathBuf>, AppleConfigError> {
    let Some(config) = configured(ctx)? else {
        return Ok(None);
    };
    if !config.cli_path.is_absolute() {
        return Err(AppleConfigError::Malformed);
    }
    // An absent binary is kept as written so that admission reports it.
    Ok(Some(
        config.cli_path.canonicalize().unwrap_or(config.cli_path),
    ))
}

#[cfg(not(target_os = "macos"))]
pub(super) async fn admission(
    _ctx: &Composition,
    _runner: &dyn ProcessRunner,
    _cancel: CancellationToken,
) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, AppleConfigError> {
    Ok(None)
}

#[cfg(target_os = "macos")]
fn configured(ctx: &Composition) -> Result<Option<noko_sandbox::AppleCliConfig>, AppleConfigError> {
    let path = ctx.home.join(".noko/config.toml");
    let check = noko_fsafe::OwnerCheck {
        want_dir: false,
        require_single_link: true,
        allowed_perm: Some(0o600),
    };
    let bytes = match noko_fsafe::read_private(&path, 1024 * 1024, &check) {
        Ok(bytes) => bytes,
        Err(noko_fsafe::FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound =>
        {
            return Ok(None);
        }
        Err(_) => return Err(AppleConfigError::Malformed),
    };
    let text = std::str::from_utf8(&bytes).map_err(|_| AppleConfigError::Malformed)?;
    let config: toml::Value = toml::from_str(text).map_err(|_| AppleConfigError::Malformed)?;
    let Some(sandbox) = config.get("sandbox") else {
        return Ok(None);
    };
    let sandbox = sandbox.as_table().ok_or(AppleConfigError::Malformed)?;
    let Some(apple) = sandbox.get("apple_container") else {
        return Ok(None);
    };
    let apple = apple.as_table().ok_or(AppleConfigError::Malformed)?;
    match apple.get("enabled") {
        None | Some(toml::Value::Boolean(false)) => return Ok(None),
        Some(toml::Value::Boolean(true)) => {}
        _ => return Err(AppleConfigError::Malformed),
    }
    let cli_path = apple
        .get("cli_path")
        .and_then(toml::Value::as_str)
        .ok_or(AppleConfigError::Malformed)?;
    let versions = apple
        .get("allowed_versions")
        .and_then(toml::Value::as_array)
        .ok_or(AppleConfigError::Malformed)?;
    let versions = versions
        .iter()
        .map(|v| v.as_str().filter(|s| !s.is_empty()).map(str::to_owned))
        .collect::<Option<Vec<_>>>()
        .filter(|v| !v.is_empty())
        .ok_or(AppleConfigError::Malformed)?;
    let trust_admin_group = match apple.get("trust_admin_group") {
        None => false,
        Some(value) => value.as_bool().ok_or(AppleConfigError::Malformed)?,
    };
    Ok(Some(noko_sandbox::AppleCliConfig {
        cli_path: cli_path.into(),
        allowed_versions: versions,
        trust_admin_group,
    }))
}

#[cfg(target_os = "macos")]
pub(super) async fn admission(
    ctx: &Composition,
    runner: &dyn ProcessRunner,
    cancel: CancellationToken,
) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, AppleConfigError> {
    let Some(config) = configured(ctx)? else {
        return Ok(None);
    };
    let verified =
        noko_sandbox::AppleContainerAdmission::verify_cli(&config, runner, cancel.clone())
            .await
            .map_err(AppleConfigError::Verification)?;
    let app_root = ctx
        .app_root
        .canonicalize()
        .map_err(|_| AppleConfigError::Malformed)?;
    let (custody, _) =
        noko_sandbox::MountStagingCustody::open(&app_root, &verified, runner, cancel)
            .await
            .map_err(AppleConfigError::Verification)?;
    Ok(Some(Arc::new(noko_sandbox::AppleContainerAdmission::new(
        verified, custody,
    ))))
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use noko_procrun::{CommandSpec, ProcrunError, RunResult};
    use std::{future::Future, os::unix::fs::PermissionsExt, path::Path, pin::Pin};

    struct Runner;

    impl ProcessRunner for Runner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                let mut result = RunResult::default();
                if spec.args.first().is_some_and(|arg| arg == "--version") {
                    result.stdout =
                        b"container CLI version 9.9.9 (build: release, commit: x)\n".to_vec();
                }
                Ok(result)
            })
        }
    }

    fn context(root: &Path) -> Composition {
        Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: root.to_path_buf(),
            cwd: root.to_path_buf(),
            app_root: root.join("app"),
            executable: root.join("noko"),
        }
    }

    fn write_config(root: &Path, contents: &str, mode: u32) {
        let dir = root.join(".noko");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.toml");
        std::fs::write(&path, contents).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    }

    #[tokio::test]
    async fn admission_reads_private_operator_config() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let ctx = context(&root);
        assert!(
            admission(&ctx, &Runner, CancellationToken::new())
                .await
                .unwrap()
                .is_none()
        );
        for config in [
            "",
            "[sandbox]\n",
            "[sandbox.apple_container]\nenabled = false\n",
            "[sandbox.apple_container]\n",
        ] {
            write_config(&root, config, 0o600);
            assert!(
                admission(&ctx, &Runner, CancellationToken::new())
                    .await
                    .unwrap()
                    .is_none(),
                "{config}"
            );
        }
        for config in [
            "sandbox = 'invalid'\n",
            "[sandbox]\napple_container = 'invalid'\n",
            "[sandbox.apple_container]\nenabled = 'yes'\n",
            "[sandbox.apple_container]\nenabled = true\nallowed_versions = ['9.9.9']\n",
            "[sandbox.apple_container]\nenabled = true\ncli_path = '/fake'\nallowed_versions = []\n",
            "[sandbox.apple_container]\nenabled = true\ncli_path = '/fake'\nallowed_versions = [1]\n",
            "[sandbox.apple_container]\nenabled = true\ncli_path = '/fake'\nallowed_versions = ['9.9.9']\ntrust_admin_group = 'invalid'\n",
        ] {
            write_config(&root, config, 0o600);
            assert!(
                matches!(
                    admission(&ctx, &Runner, CancellationToken::new()).await,
                    Err(AppleConfigError::Malformed)
                ),
                "{config}"
            );
        }
        write_config(&root, "[sandbox.apple_container]\nenabled = false\n", 0o644);
        assert!(matches!(
            admission(&ctx, &Runner, CancellationToken::new()).await,
            Err(AppleConfigError::Malformed)
        ));

        let libexec = root.join("libexec");
        std::fs::create_dir(&libexec).unwrap();
        std::fs::create_dir(libexec.join("container-plugins")).unwrap();
        let cli = libexec.join("container");
        std::fs::copy("/usr/bin/true", &cli).unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::create_dir(&ctx.app_root).unwrap();
        // The app root may be reached through a symlink (for example /var on macOS).
        let link = root.join("app-link");
        std::os::unix::fs::symlink(&ctx.app_root, &link).unwrap();
        let ctx = Composition {
            app_root: link,
            ..ctx
        };
        let config = format!(
            "[sandbox.apple_container]\nenabled = true\ncli_path = {:?}\nallowed_versions = ['9.9.9']\ntrust_admin_group = true\n",
            cli.to_str().unwrap()
        );
        write_config(&root, &config, 0o600);
        assert!(
            admission(&ctx, &Runner, CancellationToken::new())
                .await
                .unwrap()
                .is_some()
        );

        let malformed = AppleConfigError::Malformed.to_string();
        let verification =
            AppleConfigError::Verification(noko_sandbox::AppleAdmissionError::CliPath).to_string();
        for display in [malformed, verification] {
            assert!(!display.contains(root.to_str().unwrap()));
            assert!(!display.contains("9.9.9"));
            assert!(!display.contains("/fake"));
        }
    }
}
