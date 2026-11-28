#![forbid(unsafe_code)]

pub mod mutation;

use noko_plugin_gmarketing_core::{Action, PolicyError};

/// Enforce customer ownership and apply confirmations before removal.
pub fn check_removal(
    action: Action,
    customer: &str,
    resource: &str,
    confirm_customer: Option<&str>,
    confirm_resource: Option<&str>,
) -> Result<(), PolicyError> {
    let mut parts = resource.split('/');
    if parts.next() != Some("customers")
        || parts.next() != Some(customer)
        || parts.next().filter(|s| !s.is_empty()).is_none()
        || parts.next().filter(|s| !s.is_empty()).is_none()
        || parts.next().is_some()
        || customer.is_empty()
    {
        return Err(PolicyError::InvalidResource);
    }
    if action == Action::Apply && confirm_customer != Some(customer) {
        return Err(PolicyError::CustomerConfirmation);
    }
    if action == Action::Apply && confirm_resource != Some(resource) {
        return Err(PolicyError::ResourceConfirmation);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requires_matching_customer_and_resource() {
        let resource = "customers/123/campaigns/456";
        assert!(check_removal(Action::Apply, "123", resource, Some("123"), Some(resource)).is_ok());
        assert_eq!(
            check_removal(Action::Plan, "999", resource, None, None),
            Err(PolicyError::InvalidResource)
        );
        assert_eq!(
            check_removal(Action::Apply, "123", resource, Some("123"), None),
            Err(PolicyError::ResourceConfirmation)
        );
    }
}
