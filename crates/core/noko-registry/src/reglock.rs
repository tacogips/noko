//! Explicit registry lock hierarchy.
use noko_flock::{FlockError, LockGuard, LockKey, LockMode, LockRegistry};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

/// Failure to acquire a registry lock.
#[derive(Debug, thiserror::Error)]
pub enum LockError {
    #[error("lock order violation")]
    OrderViolation,
    #[error("lock is held by another owner")]
    WouldBlock,
    #[error(transparent)]
    Flock(#[from] FlockError),
}
/// A non-global holder retaining the operating-system lock guards.
#[derive(Debug, Default)]
pub struct Held {
    catalog: Option<LockGuard>,
    activation: Option<LockGuard>,
    origins: BTreeMap<String, LockGuard>,
}
impl Held {
    pub fn new() -> Self {
        Self::default()
    }
    fn acquire(registry: &LockRegistry, path: &Path) -> Result<LockGuard, LockError> {
        registry
            .try_acquire(LockKey::new(path), LockMode::Exclusive, None)?
            .ok_or(LockError::WouldBlock)
    }
    pub fn acquire_catalog(
        &mut self,
        registry: &LockRegistry,
        path: &Path,
    ) -> Result<(), LockError> {
        if let Some(guard) = &self.catalog {
            return if guard.key().path() == path {
                Ok(())
            } else {
                Err(LockError::OrderViolation)
            };
        }
        if self.activation.is_some() || !self.origins.is_empty() {
            return Err(LockError::OrderViolation);
        }
        self.catalog = Some(Self::acquire(registry, path)?);
        Ok(())
    }
    pub fn acquire_activation(
        &mut self,
        registry: &LockRegistry,
        path: &Path,
    ) -> Result<(), LockError> {
        if let Some(guard) = &self.activation {
            return if guard.key().path() == path {
                Ok(())
            } else {
                Err(LockError::OrderViolation)
            };
        }
        if !self.origins.is_empty() {
            return Err(LockError::OrderViolation);
        }
        self.activation = Some(Self::acquire(registry, path)?);
        Ok(())
    }
    pub fn acquire_origin(
        &mut self,
        registry: &LockRegistry,
        origin: &str,
        path: &Path,
    ) -> Result<(), LockError> {
        if let Some(guard) = self.origins.get(origin) {
            return if guard.key().path() == path {
                Ok(())
            } else {
                Err(LockError::OrderViolation)
            };
        }
        if self
            .origins
            .last_key_value()
            .is_some_and(|(last, _)| last.as_str() >= origin)
        {
            return Err(LockError::OrderViolation);
        }
        self.origins
            .insert(origin.to_owned(), Self::acquire(registry, path)?);
        Ok(())
    }
    pub fn activation(&self, path: &Path) -> bool {
        self.activation
            .as_ref()
            .is_some_and(|guard| guard.key().path() == path)
    }
    pub fn activation_path(&self) -> Option<PathBuf> {
        self.activation
            .as_ref()
            .map(|guard| guard.key().path().to_owned())
    }
}
