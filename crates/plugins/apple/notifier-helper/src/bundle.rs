//! Staging of the standalone notification application.
use std::path::{Path, PathBuf};

use noko_plugin_apple_core::AppleError;

/// Paths of the staged application and the CLI's privacy metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StagedBundlePaths {
    pub app_dir: PathBuf,
    pub info_plist: PathBuf,
    pub executable: PathBuf,
    pub cli_info_plist: PathBuf,
}

/// Build and stage the notifier application on macOS.
#[cfg(target_os = "macos")]
pub fn stage_notifier_bundle(output_root: &Path) -> Result<StagedBundlePaths, AppleError> {
    use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        time::{Duration, SystemTime},
    };
    use tokio_util::sync::CancellationToken;

    let app_dir = output_root.join("NokoAppleNotifier.app");
    let contents = app_dir.join("Contents");
    let macos = contents.join("MacOS");
    let info_plist = contents.join("Info.plist");
    let executable = macos.join("NokoAppleNotifier");
    let cli_info_plist = output_root.join("NokoAppleInfo.plist");
    fs::create_dir_all(&macos).map_err(|_| AppleError::NativeFailure)?;
    atomic_write(&info_plist, crate::NOTIFIER_INFO_PLIST.as_bytes())?;
    atomic_write(&cli_info_plist, crate::APPLE_INFO_PLIST.as_bytes())?;
    let source = output_root.join(format!(".NokoAppleNotifier-{}.swift", uuid::Uuid::new_v4()));
    fs::write(&source, crate::NOTIFIER_SWIFT_SOURCE).map_err(|_| AppleError::NativeFailure)?;
    let temporary_executable = macos.join(format!(".NokoAppleNotifier-{}", uuid::Uuid::new_v4()));
    let mut spec = CommandSpec::new("/usr/bin/swiftc");
    spec.args = vec![
        source.to_string_lossy().into_owned(),
        "-o".into(),
        temporary_executable.to_string_lossy().into_owned(),
    ];
    spec.inherit_env = false;
    spec.deadline = Some((SystemTime::now() + Duration::from_secs(300)).into());
    spec.stdout_limit = Some(1024 * 1024);
    spec.stderr_limit = Some(1024 * 1024);
    spec.output_limit = Some(2 * 1024 * 1024);
    let result = std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| AppleError::NativeFailure)?;
        let output = runtime
            .block_on(SystemProcessRunner.run(spec, CancellationToken::new()))
            .map_err(|_| AppleError::NativeFailure)?;
        if output.exit_code != 0 || output.signaled || output.truncated {
            return Err(AppleError::NativeFailure);
        }
        Ok(())
    })
    .join()
    .map_err(|_| AppleError::NativeFailure)
    .and_then(|result| result);
    let _ = fs::remove_file(&source);
    if result.is_err() {
        let _ = fs::remove_file(&temporary_executable);
    }
    result?;
    fs::set_permissions(&temporary_executable, fs::Permissions::from_mode(0o755))
        .map_err(|_| AppleError::NativeFailure)?;
    fs::rename(&temporary_executable, &executable).map_err(|_| AppleError::NativeFailure)?;
    Ok(StagedBundlePaths {
        app_dir,
        info_plist,
        executable,
        cli_info_plist,
    })
}

#[cfg(target_os = "macos")]
fn atomic_write(path: &Path, contents: &[u8]) -> Result<(), AppleError> {
    use std::fs;
    let parent = path.parent().ok_or(AppleError::NativeFailure)?;
    let temporary = parent.join(format!(".noko-plist-{}", uuid::Uuid::new_v4()));
    let result = fs::write(&temporary, contents).and_then(|()| fs::rename(&temporary, path));
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result.map_err(|_| AppleError::NativeFailure)
}

/// The helper can only be built on macOS.
#[cfg(not(target_os = "macos"))]
pub fn stage_notifier_bundle(_output_root: &Path) -> Result<StagedBundlePaths, AppleError> {
    Err(AppleError::PlatformUnavailable)
}
