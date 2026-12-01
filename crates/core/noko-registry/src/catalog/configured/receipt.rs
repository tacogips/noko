//! Authenticated receipt lookup through the catalog's own mutable registry.
use super::{Catalog, CatalogError};
use crate::mutable::{PinOperation, PinReceipt, pin_receipt};

impl Catalog {
    /// Recover pending registry transactions and read the exact operation receipt.
    pub fn pin_receipt(
        &self,
        operation: &PinOperation,
    ) -> Result<Option<PinReceipt>, CatalogError> {
        let session = self
            .optional_session()?
            .ok_or(CatalogError::InvalidSource)?;
        Ok(pin_receipt::read(&session.state, operation)?)
    }
}
