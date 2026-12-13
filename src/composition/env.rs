//! Capture the process environment at the composition boundary.
use super::{
    Composition,
    config::{admit_config, default_location_for_home},
};
use noko_cliargs::config_paths::{
    ConfigLocation, ConfigPathError, is_valid_abs_path, resolve_config_path,
};
use std::path::{Path, PathBuf};

#[derive(Debug, thiserror::Error)]
pub enum CaptureError {
    #[error("cannot determine current directory: {0}")]
    CurrentDirectory(#[source] std::io::Error),
    #[error("cannot determine executable: {0}")]
    Executable(#[source] std::io::Error),
    #[error("cannot determine home directory")]
    Home,
    #[error(transparent)]
    ConfigLocation(#[from] ConfigPathError),
    #[error("invalid parity configuration: {0}")]
    Parity(String),
}

pub fn args() -> Vec<String> {
    std::env::args().collect()
}

/// Stage A + Stage B composition capture from an explicit environment map (pure except config read).
pub fn capture_from_env(
    env: noko_sandbox::EnvMap,
    cwd: PathBuf,
    executable: PathBuf,
) -> Result<Composition, CaptureError> {
    let parity_overrides = parity_overrides(&env)?;
    // Stage A: resolve single config locator; fail closed (exit 2) on invalid XDG_CONFIG_HOME or missing/invalid HOME.
    let config_location = resolve_config_path(
        env.get("XDG_CONFIG_HOME").map(String::as_str),
        env.get("HOME").map(String::as_str),
    )?;
    let home = env
        .get("HOME")
        .filter(|value| is_valid_abs_path(value))
        .map(PathBuf::from)
        .ok_or(CaptureError::Home)?;
    let app_root = home.join(".noko").join("nokoapp");
    // Stage B: admit config.toml without aborting capture so `noko config {path,validate,init --force}` stay reachable.
    let config_admission = admit_config(&config_location, &home);
    Ok(Composition {
        parity_overrides,
        env,
        home,
        cwd,
        app_root,
        executable,
        config_location,
        config_admission,
    })
}

pub fn capture() -> Result<Composition, CaptureError> {
    let env = std::env::vars().collect::<noko_sandbox::EnvMap>();
    let cwd = std::env::current_dir().map_err(CaptureError::CurrentDirectory)?;
    // An unreadable or silent login.defs keeps the sandbox's default UID_MIN.
    if let Some(uid_min) = std::fs::read_to_string("/etc/login.defs")
        .ok()
        .and_then(|text| noko_sandbox::parse_login_defs_uid_min(&text))
    {
        noko_sandbox::set_system_uid_min(uid_min);
    }
    // Resolve symlinked install paths (e.g. Homebrew links) once at the
    // composition root: the plugin launcher approves the real file and opens
    // its parent without following symlinks.
    let executable = std::env::current_exe()
        .and_then(std::fs::canonicalize)
        .map_err(CaptureError::Executable)?;
    capture_from_env(env, cwd, executable)
}

/// Resolve a fallback `(ConfigLocation, ConfigAdmission)` from an explicit `home` and `env`.
pub(crate) fn resolve_config_for_parts(
    home: &Path,
    env: &noko_sandbox::EnvMap,
) -> (ConfigLocation, super::config::ConfigAdmission) {
    let location = resolve_config_path(
        env.get("XDG_CONFIG_HOME").map(String::as_str),
        home.to_str(),
    )
    .unwrap_or_else(|_| default_location_for_home(home));
    let admission = admit_config(&location, home);
    (location, admission)
}

/// Validate host-only test overrides captured at the binary boundary.
pub(crate) fn parity_overrides(
    env: &noko_sandbox::EnvMap,
) -> Result<noko_ai_agents::parity_overrides::ParityOverrides, CaptureError> {
    use noko_ai_agents::parity_overrides::{
        LauncherOverride, ParityOverrideInputs, ParityOverrides,
    };
    fn launcher(
        env: &noko_sandbox::EnvMap,
        name: &str,
    ) -> Result<Option<LauncherOverride>, CaptureError> {
        let protocol = if name == "PI" { "RPC" } else { "ACP" };
        let executable = env.get(&format!("NOKO_{name}_{protocol}_CONFINED_LAUNCHER"));
        let cwd = env.get(&format!("NOKO_{name}_{protocol}_WORKING_DIR"));
        match (executable, cwd) {
            (None, None) => Ok(None),
            (Some(executable), Some(cwd)) => Ok(Some(LauncherOverride {
                launcher: executable.into(),
                working_dir: cwd.into(),
            })),
            _ => Err(CaptureError::Parity(format!(
                "{name} launcher and working directory must be supplied together"
            ))),
        }
    }
    let inputs = ParityOverrideInputs {
        openrouter_base_url: env.get("NOKO_PARITY_OPENROUTER_BASE_URL").cloned(),
        cursor: launcher(env, "CURSOR")?,
        kiro: launcher(env, "KIRO")?,
        muse: launcher(env, "MUSE")?,
        opencode: launcher(env, "OPENCODE")?,
        pi: launcher(env, "PI")?,
    };
    ParityOverrides::validate(
        inputs,
        env.get("NOKO_PARITY_MODE")
            .is_some_and(|value| value == "1"),
    )
    .map_err(|e| CaptureError::Parity(format!("{e:?}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn captured_overrides_require_mode_and_loopback() {
        let mut env = noko_sandbox::EnvMap::new();
        env.insert(
            "NOKO_PARITY_OPENROUTER_BASE_URL".into(),
            "http://127.0.0.1:4321/api".into(),
        );
        assert!(parity_overrides(&env).is_err());
        env.insert("NOKO_PARITY_MODE".into(), "1".into());
        let valid = parity_overrides(&env).unwrap();
        assert_eq!(
            valid.openrouter_base_url().unwrap().as_str(),
            "http://127.0.0.1:4321/api"
        );
        env.insert(
            "NOKO_PARITY_OPENROUTER_BASE_URL".into(),
            "http://example.com/api".into(),
        );
        assert!(parity_overrides(&env).is_err());
    }

    #[test]
    fn muse_override_requires_parity_mode_and_both_paths() {
        let mut env = noko_sandbox::EnvMap::from([
            ("NOKO_MUSE_ACP_CONFINED_LAUNCHER".into(), "/tmp/muse".into()),
            ("NOKO_MUSE_ACP_WORKING_DIR".into(), "/tmp".into()),
        ]);
        assert!(parity_overrides(&env).is_err());
        env.insert("NOKO_PARITY_MODE".into(), "1".into());
        assert_eq!(
            parity_overrides(&env).unwrap().muse().unwrap().launcher,
            PathBuf::from("/tmp/muse")
        );
        env.remove("NOKO_MUSE_ACP_WORKING_DIR");
        assert!(parity_overrides(&env).is_err());
    }

    #[test]
    fn pi_rpc_override_is_captured() {
        let env = noko_sandbox::EnvMap::from([
            ("NOKO_PARITY_MODE".into(), "1".into()),
            ("NOKO_PI_RPC_CONFINED_LAUNCHER".into(), "/tmp/agent".into()),
            ("NOKO_PI_RPC_WORKING_DIR".into(), "/tmp".into()),
        ]);
        assert_eq!(
            parity_overrides(&env).unwrap().pi().unwrap().launcher,
            PathBuf::from("/tmp/agent")
        );
    }

    #[test]
    fn stage_a_fails_on_relative_xdg_and_stage_b_preserves_invalid_config() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let bad_env = noko_sandbox::EnvMap::from([
            ("HOME".into(), root.display().to_string()),
            ("XDG_CONFIG_HOME".into(), "relative/xdg".into()),
        ]);
        assert!(matches!(
            capture_from_env(bad_env, root.clone(), root.join("noko")),
            Err(CaptureError::ConfigLocation(
                ConfigPathError::InvalidXdgConfigHome(_)
            ))
        ));

        let xdg = root.join("xdg");
        let cfg = xdg.join("noko/config.toml");
        noko_fsafe::ensure_private_dir(cfg.parent().unwrap(), &Default::default()).unwrap();
        noko_fsafe::write_private(&cfg, b"[paths\nbad").unwrap();
        let env = noko_sandbox::EnvMap::from([
            ("HOME".into(), root.display().to_string()),
            ("XDG_CONFIG_HOME".into(), xdg.display().to_string()),
        ]);
        let comp = capture_from_env(env, root.clone(), root.join("noko")).unwrap();
        assert_eq!(comp.config_location().path, cfg);
        assert!(matches!(
            comp.config_admission(),
            crate::composition::config::ConfigAdmission::Invalid(_)
        ));
        assert!(comp.runtime_config().is_err());
    }
}
