//! Google Ads customer creation.
use noko_plugin_gmarketing_core::{
    Action, PolicyError,
    ads::{AdsError, AdsTransport},
};
use serde_json::{Value, json};

/// Customer creation fields.
pub struct CustomerClient<'a> {
    pub manager: &'a str,
    pub descriptive_name: &'a str,
    pub currency_code: &'a str,
    pub time_zone: &'a str,
}
#[derive(Debug, thiserror::Error)]
pub enum CustomerClientError {
    #[error(transparent)]
    Policy(#[from] PolicyError),
    #[error(transparent)]
    Transport(#[from] AdsError),
}

/// Build or apply a customer creation request; validate is unsupported.
pub async fn create_customer_client<T: AdsTransport>(
    transport: &T,
    action: Action,
    customer: &CustomerClient<'_>,
    confirmation: Option<&str>,
) -> Result<Value, CustomerClientError> {
    if action == Action::Validate {
        return Err(PolicyError::UnsupportedAction.into());
    }
    if customer.manager.is_empty()
        || !customer.manager.bytes().all(|b| b.is_ascii_digit())
        || customer.descriptive_name.trim().is_empty()
        || customer.currency_code.is_empty()
        || customer.time_zone.is_empty()
    {
        return Err(PolicyError::InvalidResource.into());
    }
    if action == Action::Apply && confirmation != Some(customer.manager) {
        return Err(PolicyError::CustomerConfirmation.into());
    }
    let body = json!({"customerClient":{"descriptiveName":customer.descriptive_name,"currencyCode":customer.currency_code,"timeZone":customer.time_zone}});
    if action == Action::Plan {
        return Ok(body);
    }
    Ok(transport
        .post(customer.manager, ":createCustomerClient", body)
        .await?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{future::Future, pin::Pin, sync::Mutex};
    struct Mock(Mutex<usize>);
    impl AdsTransport for Mock {
        fn post<'a>(
            &'a self,
            _: &'a str,
            _: &'a str,
            body: Value,
        ) -> Pin<Box<dyn Future<Output = Result<Value, AdsError>> + Send + 'a>> {
            Box::pin(async move {
                *self.0.lock().unwrap() += 1;
                Ok(body)
            })
        }
    }
    #[tokio::test]
    async fn plan_and_confirmation_never_dispatch() {
        let mock = Mock(Mutex::new(0));
        let input = CustomerClient {
            manager: "123",
            descriptive_name: "new",
            currency_code: "USD",
            time_zone: "UTC",
        };
        assert!(
            create_customer_client(&mock, Action::Plan, &input, None)
                .await
                .is_ok()
        );
        assert!(
            create_customer_client(&mock, Action::Apply, &input, None)
                .await
                .is_err()
        );
        assert!(
            create_customer_client(&mock, Action::Validate, &input, None)
                .await
                .is_err()
        );
        assert_eq!(*mock.0.lock().unwrap(), 0);
        assert!(
            create_customer_client(&mock, Action::Apply, &input, Some("123"))
                .await
                .is_ok()
        );
        assert_eq!(*mock.0.lock().unwrap(), 1);
    }
}
