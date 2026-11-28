//! Concrete manager link requests for Google Ads.
use crate::{LinkStep, execute::LinkExecutor};
use noko_plugin_gmarketing_core::ads::{AdsError, AdsTransport};
use serde_json::json;
use std::{future::Future, pin::Pin};
use tokio::sync::Mutex;

#[derive(Default)]
struct LinkData {
    resource: Option<String>,
    link_id: Option<String>,
}

/// Maintains the invitation resource and link ID between single-shot steps.
pub struct ManagerLinkExecutor<T> {
    transport: T,
    manager: String,
    client: String,
    data: Mutex<LinkData>,
}
impl<T> ManagerLinkExecutor<T> {
    /// Construct with decimal Google Ads customer IDs.
    pub fn new(transport: T, manager: String, client: String) -> Result<Self, AdsError> {
        if manager.is_empty()
            || client.is_empty()
            || !manager.bytes().all(|b| b.is_ascii_digit())
            || !client.bytes().all(|b| b.is_ascii_digit())
        {
            return Err(AdsError::InvalidRequest);
        }
        Ok(Self {
            transport,
            manager,
            client,
            data: Mutex::new(LinkData::default()),
        })
    }
}
impl<T: AdsTransport> LinkExecutor for ManagerLinkExecutor<T> {
    type Error = AdsError;
    fn manager(&self) -> &str {
        &self.manager
    }
    fn client(&self) -> &str {
        &self.client
    }
    fn execute<'a>(
        &'a self,
        step: LinkStep,
        validate_only: bool,
    ) -> Pin<Box<dyn Future<Output = Result<(), AdsError>> + Send + 'a>> {
        Box::pin(async move {
            let mut data = self.data.lock().await;
            match step {
                LinkStep::Invite => {
                    let body = json!({"operation":{"create":{"clientCustomer":format!("customers/{}",self.client),"status":"PENDING"}},"validateOnly":validate_only});
                    let result = self
                        .transport
                        .post(&self.manager, "customerClientLinks:mutate", body)
                        .await?;
                    let resource = result
                        .pointer("/result/resourceName")
                        .and_then(|v| v.as_str())
                        .ok_or(AdsError::InvalidResponse)?;
                    let expected = format!(
                        "customers/{}/customerClientLinks/{}~",
                        self.manager, self.client
                    );
                    let suffix = resource
                        .strip_prefix(&expected)
                        .filter(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()))
                        .ok_or(AdsError::InvalidResponse)?;
                    let _ = suffix;
                    data.resource = Some(resource.to_owned());
                }
                LinkStep::Lookup => {
                    let resource = data.resource.as_deref().ok_or(AdsError::InvalidRequest)?;
                    let query = format!(
                        "SELECT customer_client_link.manager_link_id FROM customer_client_link WHERE customer_client_link.resource_name = '{resource}'"
                    );
                    let result = self
                        .transport
                        .post(&self.manager, "googleAds:search", json!({"query":query}))
                        .await?;
                    let id = result
                        .pointer("/results/0/customerClientLink/managerLinkId")
                        .and_then(|v| v.as_str())
                        .filter(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()))
                        .ok_or(AdsError::InvalidResponse)?;
                    data.link_id = Some(id.to_owned());
                }
                LinkStep::Accept => {
                    let id = data.link_id.as_deref().ok_or(AdsError::InvalidRequest)?;
                    let resource = format!(
                        "customers/{}/customerManagerLinks/{}~{}",
                        self.client, self.manager, id
                    );
                    let body = json!({"operations":[{"updateMask":"status","update":{"resourceName":resource,"status":"ACTIVE"}}],"validateOnly":validate_only});
                    self.transport
                        .post(&self.client, "customerManagerLinks:mutate", body)
                        .await?;
                }
            }
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{LinkProgress, execute::link};
    use noko_plugin_gmarketing_core::Action;
    use serde_json::Value;
    use std::sync::Arc;
    struct Mock(Arc<Mutex<Vec<String>>>);
    impl AdsTransport for Mock {
        fn post<'a>(
            &'a self,
            _: &'a str,
            method: &'a str,
            _: Value,
        ) -> Pin<Box<dyn Future<Output = Result<Value, AdsError>> + Send + 'a>> {
            Box::pin(async move {
                self.0.lock().await.push(method.to_owned());
                match method {
                    "customerClientLinks:mutate" => {
                        Ok(json!({"result":{"resourceName":"customers/1/customerClientLinks/2~3"}}))
                    }
                    "googleAds:search" => {
                        Ok(json!({"results":[{"customerClientLink":{"managerLinkId":"3"}}]}))
                    }
                    "customerManagerLinks:mutate" => Ok(json!({})),
                    _ => Err(AdsError::InvalidRequest),
                }
            })
        }
    }
    #[tokio::test]
    async fn invokes_ordered_operations_once() {
        let calls = Arc::new(Mutex::new(vec![]));
        let executor =
            ManagerLinkExecutor::new(Mock(calls.clone()), "1".into(), "2".into()).unwrap();
        let mut progress = LinkProgress::default();
        assert!(
            link(
                &executor,
                Action::Apply,
                "1",
                "2",
                Some("1"),
                Some("2"),
                &mut progress
            )
            .await
            .is_ok()
        );
        assert_eq!(
            *calls.lock().await,
            [
                "customerClientLinks:mutate",
                "googleAds:search",
                "customerManagerLinks:mutate"
            ]
        );
        assert!(
            link(
                &executor,
                Action::Apply,
                "1",
                "2",
                Some("1"),
                Some("2"),
                &mut progress
            )
            .await
            .is_ok()
        );
        assert_eq!(calls.lock().await.len(), 3);
    }

    struct EmptyValidation(Arc<Mutex<Vec<String>>>);
    impl AdsTransport for EmptyValidation {
        fn post<'a>(
            &'a self,
            _: &'a str,
            method: &'a str,
            body: Value,
        ) -> Pin<Box<dyn Future<Output = Result<Value, AdsError>> + Send + 'a>> {
            Box::pin(async move {
                self.0.lock().await.push(method.to_owned());
                assert_eq!(body["validateOnly"], true);
                Ok(json!({}))
            })
        }
    }
    #[tokio::test]
    async fn empty_validation_does_not_guess_link_or_call_apply() {
        let calls = Arc::new(Mutex::new(vec![]));
        let executor =
            ManagerLinkExecutor::new(EmptyValidation(calls.clone()), "1".into(), "2".into())
                .unwrap();
        let mut progress = LinkProgress::default();
        assert!(
            link(
                &executor,
                Action::Validate,
                "1",
                "2",
                None,
                None,
                &mut progress
            )
            .await
            .is_err()
        );
        assert_eq!(*calls.lock().await, ["customerClientLinks:mutate"]);
        assert_eq!(progress.next_step(), Some(LinkStep::Invite));
    }
}
