//! Capture the process environment at the composition boundary.
use super::Composition;
use std::path::PathBuf;
#[derive(Debug, thiserror::Error)]
pub enum CaptureError {
    #[error("cannot determine current directory: {0}")]
    CurrentDirectory(#[source] std::io::Error),
    #[error("cannot determine executable: {0}")]
    Executable(#[source] std::io::Error),
    #[error("cannot determine home directory")]
    Home,
    #[error("invalid parity configuration: {0}")]
    Parity(String),
}
pub fn args() -> Vec<String> {
    std::env::args().collect()
}
pub fn capture() -> Result<Composition, CaptureError> {
    let env = std::env::vars().collect::<noko_sandbox::EnvMap>();
    let parity_overrides = parity_overrides(&env)?;
    let home = env
        .get("HOME")
        .map(PathBuf::from)
        .ok_or(CaptureError::Home)?;
    let cwd = std::env::current_dir().map_err(CaptureError::CurrentDirectory)?;
    let app_root = home.join(".noko").join("nokoapp");
    // An unreadable or silent login.defs keeps the sandbox's default UID_MIN.
    if let Some(uid_min) = std::fs::read_to_string("/etc/login.defs")
        .ok()
        .and_then(|text| noko_sandbox::parse_login_defs_uid_min(&text))
    {
        noko_sandbox::set_system_uid_min(uid_min);
    }
    Ok(Composition {
        parity_overrides,
        env,
        home,
        cwd,
        app_root,
        // Resolve symlinked install paths (e.g. Homebrew links) once at the
        // composition root: the plugin launcher approves the real file and opens
        // its parent without following symlinks.
        executable: std::env::current_exe()
            .and_then(std::fs::canonicalize)
            .map_err(CaptureError::Executable)?,
    })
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
}
