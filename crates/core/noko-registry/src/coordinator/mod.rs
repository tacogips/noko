//! Ordered registry coordination and consolidation recovery decisions.

pub mod consolidate;

use std::path::Path;

use crate::reglock::{Held, LockError};
use noko_flock::LockRegistry;

/// Error from acquiring the registry locks or from the coordinated operation.
#[derive(Debug)]
pub enum CoordinatedError<E> {
    /// A required lock was unavailable or violated the lock hierarchy.
    Lock(LockError),
    /// Recovery or the requested operation failed.
    Operation(E),
}

/// Serializes catalog operations with activation and recovers before use.
pub struct Coordinator<'a> {
    registry: &'a LockRegistry,
    catalog_path: &'a Path,
    activation_path: &'a Path,
}

impl<'a> Coordinator<'a> {
    pub fn new(
        registry: &'a LockRegistry,
        catalog_path: &'a Path,
        activation_path: &'a Path,
    ) -> Self {
        Self {
            registry,
            catalog_path,
            activation_path,
        }
    }

    /// Run recovery and then the body with both locks held in the required order.
    pub fn coordinated<T, E>(
        &self,
        recover: impl FnOnce(&Held) -> Result<(), E>,
        body: impl FnOnce(&Held) -> Result<T, E>,
    ) -> Result<T, CoordinatedError<E>> {
        let mut held = Held::new();
        held.acquire_catalog(self.registry, self.catalog_path)
            .map_err(CoordinatedError::Lock)?;
        held.acquire_activation(self.registry, self.activation_path)
            .map_err(CoordinatedError::Lock)?;
        recover(&held).map_err(CoordinatedError::Operation)?;
        body(&held).map_err(CoordinatedError::Operation)
    }

    /// Run recovery, then hold the requested origins in their canonical order
    /// for the duration of the coordinated operation.
    pub fn coordinated_with_origins<T, E>(
        &self,
        origins: &[(&str, &Path)],
        recover: impl FnOnce(&Held) -> Result<(), E>,
        body: impl FnOnce(&Held) -> Result<T, E>,
    ) -> Result<T, CoordinatedError<E>> {
        let mut held = Held::new();
        held.acquire_catalog(self.registry, self.catalog_path)
            .map_err(CoordinatedError::Lock)?;
        held.acquire_activation(self.registry, self.activation_path)
            .map_err(CoordinatedError::Lock)?;
        recover(&held).map_err(CoordinatedError::Operation)?;
        let mut ordered = origins.to_vec();
        ordered.sort_unstable_by(|a, b| a.0.cmp(b.0));
        for (origin, path) in ordered {
            held.acquire_origin(self.registry, origin, path)
                .map_err(CoordinatedError::Lock)?;
        }
        body(&held).map_err(CoordinatedError::Operation)
    }
}
