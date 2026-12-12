//! Single-attempt Cloud Billing HTTP implementation.
use super::{BillingError, BillingPlan, consume_plan, plan_billing_change, verify_plan};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use ring::digest;
use std::{path::Path, sync::Arc};
use tokio_util::sync::CancellationToken;

const ORIGIN: &str = "https://cloudbilling.googleapis.com";
const RESPONSE_LIMIT: u64 = 1_048_576;

/// Creation time and validity period, in seconds.
pub struct PlanWindow {
    pub now: u64,
    pub ttl: u64,
}

/// A single-attempt client for live billing fingerprints and updates.
pub struct BillingHttpClient {
    transport: Arc<dyn HttpDoer>,
    origin: String,
}

impl Default for BillingHttpClient {
    fn default() -> Self {
        Self::new()
    }
}

impl BillingHttpClient {
    #[must_use]
    pub fn new() -> Self {
        Self {
            transport: Arc::new(HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            })),
            origin: ORIGIN.to_owned(),
        }
    }

    async fn request(
        &self,
        method: ::http::Method,
        project: &str,
        token: &str,
        body: Bytes,
        cancel: &CancellationToken,
    ) -> Result<Vec<u8>, BillingError> {
        if token.is_empty() || noko_plugin_gservice_read::iam_permissions_path(project).is_none() {
            return Err(BillingError::InvalidPlan);
        }
        let request = ::http::Request::builder()
            .method(method)
            .uri(format!("{}/v1/{project}/billingInfo", self.origin))
            .header(::http::header::AUTHORIZATION, format!("Bearer {token}"))
            .header(::http::header::CONTENT_TYPE, "application/json")
            .body(body)
            .map_err(|_| BillingError::InvalidPlan)?;
        let response = self
            .transport
            .execute(request, cancel)
            .await
            .map_err(|_| BillingError::Provider)?;
        let success = response.status().is_success();
        let body = noko_httpx::read_body(response, RESPONSE_LIMIT)
            .await
            .map_err(|_| BillingError::Provider)?;
        if !success {
            return Err(BillingError::Provider);
        }
        Ok(body)
    }

    async fn fingerprint(
        &self,
        project: &str,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<String, BillingError> {
        let body = self
            .request(::http::Method::GET, project, token, Bytes::new(), cancel)
            .await?;
        let mut value: serde_json::Value =
            serde_json::from_slice(&body).map_err(|_| BillingError::Provider)?;
        value.sort_all_objects();
        let canonical = serde_json::to_vec(&value).map_err(|_| BillingError::Provider)?;
        Ok(URL_SAFE_NO_PAD.encode(digest::digest(&digest::SHA256, &canonical).as_ref()))
    }

    /// Read current billing state and sign a plan for a link or unlink operation.
    pub async fn plan(
        &self,
        project: &str,
        billing_account: &str,
        window: PlanWindow,
        key: &[u8],
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<BillingPlan, BillingError> {
        let fingerprint = self.fingerprint(project, token, cancel).await?;
        plan_billing_change(
            project,
            billing_account,
            &fingerprint,
            window.now,
            window.ttl,
            key,
        )
    }

    /// Authenticate and compare live state, persist a replay marker, then PUT once.
    pub async fn apply(
        &self,
        plan: &BillingPlan,
        key: &[u8],
        now: u64,
        replay_dir: &Path,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<(), BillingError> {
        verify_plan(plan, key, now)?;
        if self.fingerprint(&plan.project, token, cancel).await? != plan.fingerprint {
            return Err(BillingError::FingerprintDrift);
        }
        let body =
            serde_json::to_vec(&serde_json::json!({"billingAccountName": plan.billing_account}))
                .map_err(|_| BillingError::InvalidPlan)?;
        consume_plan(plan, replay_dir)?;
        self.request(
            ::http::Method::PUT,
            &plan.project,
            token,
            Bytes::from(body),
            cancel,
        )
        .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    #[tokio::test]
    async fn fingerprint_uses_sorted_json_at_every_depth() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v1/projects/p/billingInfo"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_raw(r#"{"z":0,"a":{"z":1,"b":2}}"#, "application/json"),
            )
            .mount(&server)
            .await;
        let client = BillingHttpClient {
            origin: server.uri(),
            ..BillingHttpClient::new()
        };
        let fingerprint = client
            .fingerprint("projects/p", "token", &CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(fingerprint, "q9Hm8LYj3R5wYcS8tVh5UnZ7afjp-lEVEzEBAkL21UA");
    }

    #[tokio::test]
    async fn real_http_apply_sends_one_put_and_rejects_replay() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/v1/projects/p/billingInfo"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"billingEnabled":false})),
            )
            .expect(3)
            .mount(&server)
            .await;
        Mock::given(method("PUT"))
            .and(path("/v1/projects/p/billingInfo"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .expect(1)
            .mount(&server)
            .await;
        let client = BillingHttpClient {
            origin: server.uri(),
            ..BillingHttpClient::new()
        };
        let cancel = CancellationToken::new();
        let key = [1_u8; 32];
        let plan = client
            .plan(
                "projects/p",
                "billingAccounts/a",
                PlanWindow { now: 100, ttl: 60 },
                &key,
                "token",
                &cancel,
            )
            .await
            .unwrap();
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap().join("replay");
        client
            .apply(&plan, &key, 101, &dir, "token", &cancel)
            .await
            .unwrap();
        assert!(matches!(
            client.apply(&plan, &key, 101, &dir, "token", &cancel).await,
            Err(BillingError::AlreadyConsumed)
        ));
    }
}
