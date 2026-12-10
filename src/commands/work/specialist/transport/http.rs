use noko_httpx::{bytes, http};
use std::{future::Future, pin::Pin};

// The authorization value is deliberately omitted from Debug output.
pub(crate) struct HttpRequest {
    pub method: &'static str,
    pub url: String,
    pub token: String,
    pub body: Vec<u8>,
}
pub(crate) struct HttpResponse {
    pub status: u16,
    pub retry_after: Option<String>,
    pub body: Vec<u8>,
}
pub(crate) trait SpecialistHttpTransport: Send + Sync {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>>;
}

/// Direct HTTPS transport. Errors are deliberately reduced to a non-sensitive value.
pub(crate) struct HttpxTransport {
    client: noko_httpx::HttpxClient,
    cancel: tokio_util::sync::CancellationToken,
}

impl Default for HttpxTransport {
    fn default() -> Self {
        Self::new(tokio_util::sync::CancellationToken::new())
    }
}

impl HttpxTransport {
    pub(crate) fn new(cancel: tokio_util::sync::CancellationToken) -> Self {
        Self {
            cancel,
            client: noko_httpx::HttpxClient::new(noko_httpx::ClientOptions {
                redirect: noko_httpx::RedirectPolicy::RefuseRedirects,
                timeout: Some(std::time::Duration::from_secs(30)),
                ..Default::default()
            }),
        }
    }
}

impl SpecialistHttpTransport for HttpxTransport {
    fn send<'a>(
        &'a self,
        request: HttpRequest,
    ) -> Pin<Box<dyn Future<Output = Result<HttpResponse, ()>> + Send + 'a>> {
        Box::pin(async move {
            use noko_httpx::HttpDoer;
            let url = url::Url::parse(&request.url).map_err(|_| ())?;
            let allowed_scheme = url.scheme() == "https"
                || cfg!(test)
                    && url.scheme() == "http"
                    && matches!(url.host_str(), Some("127.0.0.1" | "[::1]"));
            if !allowed_scheme
                || url.host_str().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
            {
                return Err(());
            }
            let outgoing = http::Request::builder()
                .method(request.method)
                .uri(url.as_str())
                .header(
                    http::header::AUTHORIZATION,
                    format!("Bearer {}", request.token),
                )
                .header(http::header::CONTENT_TYPE, "application/json")
                .body(bytes::Bytes::from(request.body))
                .map_err(|_| ())?;
            let response = self
                .client
                .execute(outgoing, &self.cancel)
                .await
                .map_err(|_| ())?;
            let status = response.status().as_u16();
            let retry_after = response
                .headers()
                .get(http::header::RETRY_AFTER)
                .and_then(|value| value.to_str().ok())
                .map(str::to_owned);
            let body = tokio::select! {
                () = self.cancel.cancelled() => return Err(()),
                result = tokio::time::timeout(
                std::time::Duration::from_secs(30),
                noko_httpx::read_body(response, 1024 * 1024),
            ) => result.map_err(|_| ())?.map_err(|_| ())?,
            };
            Ok(HttpResponse {
                status,
                retry_after,
                body,
            })
        })
    }
}
