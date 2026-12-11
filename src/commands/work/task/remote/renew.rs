use super::client::{ClientError, GraphqlTransport, payload};
use chrono::{DateTime, Utc};
use serde_json::json;
use std::{sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
const QUERY: &str = "mutation($attemptId:String!,$token:String!){heartbeatAttempt(attemptId:$attemptId,token:$token){fenced expiresAt errors{code}}}";
#[allow(clippy::too_many_arguments)]
pub(super) async fn renew(
    client: Arc<dyn GraphqlTransport>,
    attempt: String,
    token: String,
    interval: u64,
    mut expiry: DateTime<Utc>,
    stop: CancellationToken,
    cancel: CancellationToken,
    lost: CancellationToken,
) {
    let normal_delay = interval.max(1000);
    let mut delay = normal_delay;
    loop {
        let remaining = (expiry - Utc::now()).to_std().unwrap_or(Duration::ZERO);
        tokio::select! {
            _ = stop.cancelled() => return,
            _ = tokio::time::sleep(remaining) => { lost.cancel(); cancel.cancel(); return; },
            _ = tokio::time::sleep(Duration::from_millis(delay)) => {}
        }
        match client
            .post(QUERY, json!({"attemptId":attempt,"token":token}))
            .await
            .and_then(|data| payload(&data, "heartbeatAttempt").cloned())
        {
            Ok(value) if value.get("fenced").and_then(|v| v.as_bool()) == Some(false) => {
                delay = normal_delay;
                if let Some(next) = value
                    .get("expiresAt")
                    .and_then(|v| v.as_str())
                    .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                {
                    expiry = next.with_timezone(&Utc);
                }
            }
            Err(ClientError::Transport | ClientError::Status(500..=599)) if Utc::now() < expiry => {
                delay = delay.saturating_mul(2).min(30_000);
                continue;
            }
            _ => {
                lost.cancel();
                cancel.cancel();
                return;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::client::BoxFuture;
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    struct Fake {
        calls: AtomicUsize,
        fenced: bool,
        status: Option<u16>,
    }
    impl GraphqlTransport for Fake {
        fn post(
            &self,
            _query: &str,
            _variables: serde_json::Value,
        ) -> BoxFuture<'_, Result<serde_json::Value, ClientError>> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Box::pin(async move {
                if let Some(status) = self.status {
                    Err(ClientError::Status(status))
                } else if self.fenced {
                    Ok(json!({"heartbeatAttempt":{"fenced":true,"errors":[]}}))
                } else {
                    Err(ClientError::Transport)
                }
            })
        }
    }
    #[tokio::test]
    async fn renew_fenced_cancels_run() {
        let client = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            fenced: true,
            status: None,
        });
        let cancel = CancellationToken::new();
        let lost = CancellationToken::new();
        renew(
            client,
            "attempt".into(),
            "token".into(),
            1,
            Utc::now() + chrono::TimeDelta::seconds(10),
            CancellationToken::new(),
            cancel.clone(),
            lost.clone(),
        )
        .await;
        assert!(cancel.is_cancelled() && lost.is_cancelled());
    }
    #[tokio::test]
    async fn renew_http_errors_classify_by_status() {
        for (status, expected_minimum_calls) in [(503, 2), (403, 1)] {
            let client = Arc::new(Fake {
                calls: AtomicUsize::new(0),
                fenced: false,
                status: Some(status),
            });
            let cancel = CancellationToken::new();
            let lost = CancellationToken::new();
            renew(
                client.clone(),
                "attempt".into(),
                "token".into(),
                1,
                Utc::now() + chrono::TimeDelta::milliseconds(3500),
                CancellationToken::new(),
                cancel.clone(),
                lost.clone(),
            )
            .await;
            assert!(client.calls.load(Ordering::SeqCst) >= expected_minimum_calls);
            if status == 403 {
                assert_eq!(client.calls.load(Ordering::SeqCst), 1);
            }
            assert!(cancel.is_cancelled() && lost.is_cancelled());
        }
    }
    #[tokio::test]
    async fn renew_transient_error_retries_until_expiry() {
        let client = Arc::new(Fake {
            calls: AtomicUsize::new(0),
            fenced: false,
            status: None,
        });
        let cancel = CancellationToken::new();
        let lost = CancellationToken::new();
        renew(
            client.clone(),
            "attempt".into(),
            "token".into(),
            1,
            Utc::now() + chrono::TimeDelta::milliseconds(3500),
            CancellationToken::new(),
            cancel.clone(),
            lost.clone(),
        )
        .await;
        assert!(client.calls.load(Ordering::SeqCst) >= 2);
        assert!(cancel.is_cancelled() && lost.is_cancelled());
    }
}
