//! Customer-bound Google Ads removal operations.
use noko_plugin_gmarketing_core::{
    Action, PolicyError,
    ads::{AdsError, AdsTransport},
};
use serde_json::{Value, json};

/// Supported removal resource collections.
#[derive(Clone, Copy)]
pub enum Collection {
    Campaigns,
    CampaignBudgets,
    AdGroups,
    AdGroupAds,
    AdGroupCriteria,
    CampaignCriteria,
}
impl Collection {
    fn name(self) -> &'static str {
        match self {
            Self::Campaigns => "campaigns",
            Self::CampaignBudgets => "campaignBudgets",
            Self::AdGroups => "adGroups",
            Self::AdGroupAds => "adGroupAds",
            Self::AdGroupCriteria => "adGroupCriteria",
            Self::CampaignCriteria => "campaignCriteria",
        }
    }
}
#[derive(Debug, thiserror::Error)]
pub enum RemovalError {
    #[error(transparent)]
    Policy(#[from] PolicyError),
    #[error(transparent)]
    Transport(#[from] AdsError),
}

/// Construct a removal plan or dispatch one validated mutation.
pub async fn remove<T: AdsTransport>(
    transport: &T,
    action: Action,
    collection: Collection,
    customer: &str,
    resource: &str,
    confirm_customer: Option<&str>,
    confirm_resource: Option<&str>,
) -> Result<Value, RemovalError> {
    super::check_removal(
        action,
        customer,
        resource,
        confirm_customer,
        confirm_resource,
    )?;
    let mut segments = resource.split('/');
    if !customer.bytes().all(|b| b.is_ascii_digit()) || segments.nth(2) != Some(collection.name()) {
        return Err(PolicyError::InvalidResource.into());
    }
    let body =
        json!({"operations":[{"remove":resource}],"validateOnly":action == Action::Validate});
    if action == Action::Plan {
        return Ok(body);
    }
    Ok(transport
        .post(customer, &format!("{}:mutate", collection.name()), body)
        .await?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{future::Future, pin::Pin, sync::Mutex};
    struct Mock(Mutex<Vec<Value>>);
    impl AdsTransport for Mock {
        fn post<'a>(
            &'a self,
            _: &'a str,
            _: &'a str,
            body: Value,
        ) -> Pin<Box<dyn Future<Output = Result<Value, AdsError>> + Send + 'a>> {
            Box::pin(async move {
                self.0.lock().unwrap().push(body.clone());
                Ok(body)
            })
        }
    }
    #[tokio::test]
    async fn plan_and_confirmation_do_not_dispatch() {
        let mock = Mock(Mutex::new(vec![]));
        let resource = "customers/123/campaigns/456";
        assert!(
            remove(
                &mock,
                Action::Plan,
                Collection::Campaigns,
                "123",
                resource,
                None,
                None
            )
            .await
            .is_ok()
        );
        assert!(
            remove(
                &mock,
                Action::Apply,
                Collection::Campaigns,
                "123",
                resource,
                Some("123"),
                None
            )
            .await
            .is_err()
        );
        assert!(mock.0.lock().unwrap().is_empty());
        assert!(
            remove(
                &mock,
                Action::Validate,
                Collection::Campaigns,
                "123",
                resource,
                None,
                None
            )
            .await
            .is_ok()
        );
        assert_eq!(mock.0.lock().unwrap()[0]["validateOnly"], true);
    }
}
