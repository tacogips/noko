//! In-memory editable workflow copies, separate from registered definitions.
#![forbid(unsafe_code)]

use crate::error::HostPathError;
use noko_fsafe::FsafeError;
use std::{
    collections::BTreeMap,
    io,
    sync::{Arc, RwLock},
};

#[derive(Debug, Clone, Default)]
pub struct EditableCopies {
    copies: Arc<RwLock<BTreeMap<String, Vec<u8>>>>,
}

impl EditableCopies {
    pub fn new() -> Self {
        Self::default()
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
        let definition = lookup(id).ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
        let mut copies = self
            .copies
            .write()
            .map_err(|_| io::Error::other("editable copies lock poisoned"))?;
        match copies.entry(id.to_owned()) {
            std::collections::btree_map::Entry::Occupied(_) => {
                Err(io::Error::from(io::ErrorKind::AlreadyExists).into())
            }
            std::collections::btree_map::Entry::Vacant(entry) => {
                entry.insert(definition);
                Ok(())
            }
        }
    }

    pub fn list(&self) -> Result<Vec<String>, HostPathError> {
        let copies = self
            .copies
            .read()
            .map_err(|_| io::Error::other("editable copies lock poisoned"))?;
        Ok(copies.keys().cloned().collect())
    }

    pub fn read(&self, id: &str) -> Result<Vec<u8>, HostPathError> {
        Self::validate(id)?;
        let copies = self
            .copies
            .read()
            .map_err(|_| io::Error::other("editable copies lock poisoned"))?;
        let definition = copies
            .get(id)
            .ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
        if definition.len() > 16 * 1024 * 1024 {
            return Err(FsafeError::TooLarge.into());
        }
        Ok(definition.clone())
    }

    pub fn remove(&self, id: &str) -> Result<(), HostPathError> {
        Self::validate(id)?;
        let mut copies = self
            .copies
            .write()
            .map_err(|_| io::Error::other("editable copies lock poisoned"))?;
        copies
            .remove(id)
            .ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
        Ok(())
    }
}
