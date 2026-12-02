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
}
pub fn args() -> Vec<String> {
    std::env::args().collect()
}
pub fn capture() -> Result<Composition, CaptureError> {
    let env = std::env::vars().collect::<noko_sandbox::EnvMap>();
    let home = env
        .get("HOME")
        .map(PathBuf::from)
        .ok_or(CaptureError::Home)?;
    let cwd = std::env::current_dir().map_err(CaptureError::CurrentDirectory)?;
    let app_root = home.join(".noko").join("nokoapp");
    Ok(Composition {
        env,
        home,
        cwd,
        app_root,
        executable: std::env::current_exe().map_err(CaptureError::Executable)?,
    })
}
