//! Editable workflow copies, stored separately from registered definitions.
use crate::error::HostPathError;
use noko_fsafe::{FsafeError, Root};
use std::path::PathBuf;
#[derive(Debug, Clone)]
pub struct EditableCopies {
    app_root: PathBuf,
}
impl EditableCopies {
    pub fn new(app_root: PathBuf) -> Self {
        Self { app_root }
    }
    fn root(&self) -> Result<Root, HostPathError> {
        let dir = self.app_root.join("workflows/editable");
        noko_fsafe::ensure_private_dir(&dir, &Default::default())?;
        Ok(Root::open(&dir, true, None)?)
    }
    fn validate(id: &str) -> Result<(), HostPathError> {
        if !noko_fsafe::valid_component(id.as_bytes()) {
            return Err(FsafeError::InvalidPath.into());
        }
        Ok(())
    }
    pub fn create(
        &self,
        id: &str,
        lookup: &dyn Fn(&str) -> Option<Vec<u8>>,
    ) -> Result<(), HostPathError> {
        Self::validate(id)?;
        let definition =
            lookup(id).ok_or_else(|| std::io::Error::from(std::io::ErrorKind::NotFound))?;
        let root = self.root()?;
        root.mkdir_at(id, 0o700)?;
        let dir = root.open_dir(id)?;
        if let Err(error) = dir.write_atomic("definition.toml", &definition, 0o600) {
            root.remove_private_empty_dir_at(id, dir.identity())?;
            return Err(error.into());
        }
        Ok(())
    }
    pub fn list(&self) -> Result<Vec<String>, HostPathError> {
        Ok(self.root()?.names_at("")?)
    }
    pub fn read(&self, id: &str) -> Result<Vec<u8>, HostPathError> {
        Self::validate(id)?;
        Ok(self
            .root()?
            .open_dir(id)?
            .read_file("definition.toml", 16 * 1024 * 1024)?)
    }
    pub fn remove(&self, id: &str) -> Result<(), HostPathError> {
        Self::validate(id)?;
        let root = self.root()?;
        let dir = root.open_dir(id)?;
        dir.remove_file("definition.toml")?;
        root.remove_private_empty_dir_at(id, dir.identity())?;
        Ok(())
    }
}
