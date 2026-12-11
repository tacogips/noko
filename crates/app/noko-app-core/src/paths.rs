//! Paths and private host layout.
use crate::error::HostPathError;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct HostPaths {
    pub app_root: PathBuf,
}
impl HostPaths {
    fn socket(&self, path: PathBuf) -> Result<PathBuf, HostPathError> {
        #[cfg(unix)]
        let length = {
            use std::os::unix::ffi::OsStrExt;
            path.as_os_str().as_bytes().len()
        };
        #[cfg(not(unix))]
        let length = path.as_os_str().len();
        let limit = if cfg!(target_os = "macos") { 104 } else { 108 };
        if length >= limit {
            Err(HostPathError::SocketPathTooLong)
        } else {
            Ok(path)
        }
    }
    pub fn control_socket_path(&self) -> Result<PathBuf, HostPathError> {
        self.socket(self.app_root.join("control.sock"))
    }
    pub fn control_secret_path(&self) -> PathBuf {
        self.app_root.join("operator/control.secret")
    }
    pub fn plugin_socket_path(&self) -> Result<PathBuf, HostPathError> {
        self.socket(self.app_root.join("plugin/plugin-api.sock"))
    }
    pub fn logs_dir(&self) -> PathBuf {
        self.app_root.join("logs")
    }
    pub fn sessions_store_dir(&self) -> PathBuf {
        self.app_root.join("sessions")
    }
    pub fn providers_json(&self) -> PathBuf {
        self.app_root.join("providers.json")
    }
    pub fn container_registry(&self) -> PathBuf {
        self.app_root.join("containers/registry.json")
    }
    pub fn ensure_layout(&self) -> Result<(), HostPathError> {
        self.control_socket_path()?;
        self.plugin_socket_path()?;
        for dir in [
            self.app_root.clone(),
            self.app_root.join("operator"),
            self.app_root.join("plugin"),
            self.logs_dir(),
            self.app_root.join("profiles"),
            self.app_root.join("containers"),
            self.app_root.join("workflows"),
            self.app_root.join("workflows/editable"),
        ] {
            noko_fsafe::ensure_private_dir(&dir, &Default::default())?;
        }
        Ok(())
    }
}
