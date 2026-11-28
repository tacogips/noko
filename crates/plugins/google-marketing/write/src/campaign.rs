//! Atomic Google Ads Search campaign construction and dispatch.
use noko_plugin_gmarketing_core::{
    Action, PolicyError,
    ads::{AdsError, AdsTransport},
};
use serde_json::{Value, json};

/// Campaign fields used to construct one atomic operation bundle.
pub struct Campaign<'a> {
    pub customer: &'a str,
    pub name: &'a str,
    pub budget_micros: u64,
}

#[derive(Debug, thiserror::Error)]
pub enum CampaignError {
    #[error(transparent)]
    Policy(#[from] PolicyError),
    #[error("invalid campaign input")]
    InvalidInput,
    #[error(transparent)]
    Transport(#[from] AdsError),
}

/// Plan or execute an atomic Search campaign mutation.
pub async fn campaign<T: AdsTransport>(
    transport: &T,
    action: Action,
    campaign: &Campaign<'_>,
    confirmation: Option<&str>,
) -> Result<Value, CampaignError> {
    super::check_campaign(
        action,
        campaign.budget_micros,
        campaign.customer,
        confirmation,
    )?;
    if campaign.customer.is_empty()
        || !campaign.customer.bytes().all(|b| b.is_ascii_digit())
        || campaign.name.trim().is_empty()
        || campaign.budget_micros == 0
    {
        return Err(CampaignError::InvalidInput);
    }
    let budget = format!("customers/{}/campaignBudgets/-1", campaign.customer);
    let request = json!({"mutateOperations": [
        {"campaignBudgetOperation":{"create":{"resourceName":budget,"name":format!("{} budget",campaign.name),"amountMicros":campaign.budget_micros.to_string(),"deliveryMethod":"STANDARD"}}},
        {"campaignOperation":{"create":{"name":campaign.name,"advertisingChannelType":"SEARCH","status":"PAUSED","campaignBudget":budget,"manualCpc":{},"networkSettings":{"targetGoogleSearch":true,"targetSearchNetwork":true,"targetContentNetwork":false,"targetPartnerSearchNetwork":false}}}}
    ],"partialFailure":false,"validateOnly":action == Action::Validate});
    if action == Action::Plan {
        return Ok(request);
    }
    Ok(transport
        .post(campaign.customer, "googleAds:mutate", request)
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
    async fn plan_no_calls_validate_and_reject_apply() {
        let mock = Mock(Mutex::new(vec![]));
        let input = Campaign {
            customer: "123",
            name: "test",
            budget_micros: 500_000_000,
        };
        assert!(campaign(&mock, Action::Plan, &input, None).await.is_ok());
        assert!(mock.0.lock().unwrap().is_empty());
        assert!(
            campaign(&mock, Action::Apply, &input, Some("wrong"))
                .await
                .is_err()
        );
        assert!(mock.0.lock().unwrap().is_empty());
        assert!(
            campaign(&mock, Action::Validate, &input, None)
                .await
                .is_ok()
        );
        assert_eq!(mock.0.lock().unwrap()[0]["validateOnly"], true);
    }
}
