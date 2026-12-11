//! Matrix sync transport with an opaque, committed since token.
use crate::EventError;
use bytes::Bytes;
use http::{Request, header::AUTHORIZATION};
use noko_httpx::{HttpDoer, HttpxClient};
use tokio_util::sync::CancellationToken;
use url::Url;

pub type MatrixFuture<'a> = std::pin::Pin<
    Box<
        dyn std::future::Future<Output = Result<(serde_json::Value, String), EventError>>
            + Send
            + 'a,
    >,
>;
pub type MatrixHttpFuture<'a> =
    std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, EventError>> + Send + 'a>>;
pub trait MatrixHttp: Send + Sync {
    fn get<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> MatrixHttpFuture<'a>;
}
impl MatrixHttp for HttpxClient {
    fn get<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> MatrixHttpFuture<'a> {
        Box::pin(async move {
            let response = self
                .execute(request, cancel)
                .await
                .map_err(|_| EventError::Invalid("Matrix sync failed".into()))?;
            if !response.status().is_success() {
                return Err(EventError::Invalid("Matrix sync failed".into()));
            }
            Ok(noko_httpx::read_body(response, 1024 * 1024)
                .await
                .map_err(|_| EventError::Invalid("Matrix sync failed".into()))?
                .to_vec())
        })
    }
}

/// Injectable Matrix sync transport, with credentials confined to its implementation.
pub trait MatrixTransport: Send + Sync {
    fn sync<'a>(
        &'a self,
        since: Option<&'a str>,
        cancel: &'a CancellationToken,
    ) -> MatrixFuture<'a>;
}

/// An HTTPS Matrix sync client. Transport errors never include credentials.
pub struct MatrixPoller {
    endpoint: Url,
    token: noko_chat::SecretString,
    client: std::sync::Arc<dyn MatrixHttp>,
}

impl MatrixTransport for MatrixPoller {
    fn sync<'a>(
        &'a self,
        since: Option<&'a str>,
        cancel: &'a CancellationToken,
    ) -> MatrixFuture<'a> {
        Box::pin(self.poll(since, cancel))
    }
}
impl MatrixPoller {
    pub fn new(base: &str, token: noko_chat::SecretString) -> Result<Self, EventError> {
        Self::with_transport(base, token, std::sync::Arc::new(HttpxClient::default()))
    }
    pub fn with_transport(
        base: &str,
        token: noko_chat::SecretString,
        client: std::sync::Arc<dyn MatrixHttp>,
    ) -> Result<Self, EventError> {
        let mut endpoint =
            Url::parse(base).map_err(|_| EventError::Invalid("invalid Matrix URL".into()))?;
        if endpoint.scheme() != "https"
            || endpoint.host_str().is_none()
            || !endpoint.username().is_empty()
            || endpoint.password().is_some()
            || endpoint.query().is_some()
            || endpoint.fragment().is_some()
        {
            return Err(EventError::Invalid("invalid Matrix URL".into()));
        }
        endpoint.set_path("/_matrix/client/v3/sync");
        Ok(Self {
            endpoint,
            token,
            client,
        })
    }
    /// Fetch one sync batch; callers commit its next_batch after delivery settles.
    pub async fn poll(
        &self,
        since: Option<&str>,
        cancel: &CancellationToken,
    ) -> Result<(serde_json::Value, String), EventError> {
        let mut endpoint = self.endpoint.clone();
        endpoint.query_pairs_mut().append_pair("timeout", "30000");
        if let Some(since) = since {
            endpoint.query_pairs_mut().append_pair("since", since);
        }
        let request = Request::get(endpoint.as_str())
            .header(
                AUTHORIZATION,
                format!("Bearer {}", self.token.expose_secret()),
            )
            .body(Bytes::new())
            .map_err(|_| EventError::Invalid("invalid Matrix request".into()))?;
        let bytes = self
            .client
            .get(request, cancel)
            .await
            .map_err(|_| EventError::Invalid("Matrix sync failed".into()))?;
        if bytes.len() > 1024 * 1024 {
            return Err(EventError::Invalid("Matrix sync failed".into()));
        }
        let body: serde_json::Value = serde_json::from_slice(&bytes)
            .map_err(|_| EventError::Invalid("invalid Matrix response".into()))?;
        let next = body
            .get("next_batch")
            .and_then(serde_json::Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| EventError::Invalid("invalid Matrix response".into()))?
            .to_owned();
        Ok((body, next))
    }
}
