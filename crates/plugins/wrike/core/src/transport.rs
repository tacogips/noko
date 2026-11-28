//! HTTP transport with explicit Wrike origin and redirect policy.
use crate::{RedirectDecision, redirect_decision};
use bytes::Bytes;
use http::{
    HeaderMap, Method, Request, StatusCode,
    header::{HOST, LOCATION},
};
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body, strip_redirect_headers,
};
use tokio_util::sync::CancellationToken;

const MAX_RESPONSE: u64 = 16 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum TransportError {
    #[error("invalid request or redirect")]
    InvalidRequest,
    #[error("redirect refused")]
    RedirectRefused,
    #[error("HTTP transport failed")]
    Http(#[from] noko_httpx::HttpxError),
}

pub struct TransportResponse {
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

pub struct Transport {
    client: HttpxClient,
}
impl Default for Transport {
    fn default() -> Self {
        Self::new()
    }
}
impl Transport {
    pub fn new() -> Self {
        Self {
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            }),
        }
    }
    pub async fn send(
        &self,
        request: Request<Bytes>,
        cancel: &CancellationToken,
    ) -> Result<TransportResponse, TransportError> {
        let (parts, body) = request.into_parts();
        if parts
            .uri
            .authority()
            .is_some_and(|a| a.as_str().contains('@'))
        {
            return Err(TransportError::InvalidRequest);
        }
        let mut url =
            url::Url::parse(&parts.uri.to_string()).map_err(|_| TransportError::InvalidRequest)?;
        if matches!(
            redirect_decision(&Method::GET, &url, &url, 0),
            RedirectDecision::Refuse
        ) {
            return Err(TransportError::InvalidRequest);
        }
        let mut headers = parts.headers;
        headers.remove(HOST);
        let method = parts.method;
        for hops in 0..=10 {
            let mut outgoing = Request::builder()
                .method(method.clone())
                .uri(url.as_str())
                .body(body.clone())
                .map_err(|_| TransportError::InvalidRequest)?;
            *outgoing.headers_mut() = headers.clone();
            let response = self.client.execute(outgoing, cancel).await?;
            if matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
                if !body.is_empty() {
                    return Err(TransportError::RedirectRefused);
                }
                let location = response
                    .headers()
                    .get(LOCATION)
                    .ok_or(TransportError::RedirectRefused)?
                    .to_str()
                    .map_err(|_| TransportError::RedirectRefused)?;
                let authority = location
                    .strip_prefix("//")
                    .or_else(|| location.split_once("://").map(|(_, tail)| tail));
                if authority.is_some_and(|s| {
                    s.split(['/', '?', '#'])
                        .next()
                        .is_some_and(|a| a.contains('@'))
                }) {
                    return Err(TransportError::RedirectRefused);
                }
                let target = url
                    .join(location)
                    .map_err(|_| TransportError::RedirectRefused)?;
                match redirect_decision(&method, &url, &target, hops) {
                    RedirectDecision::Refuse => return Err(TransportError::RedirectRefused),
                    RedirectDecision::FollowWithoutCredentials => {
                        headers = strip_redirect_headers(&headers, &[])
                    }
                    RedirectDecision::Follow => (),
                }
                headers.remove(HOST);
                url = target;
                continue;
            }
            let status = response.status();
            let headers = response.headers().clone();
            let body = read_body(response, MAX_RESPONSE).await?;
            return Ok(TransportResponse {
                status,
                headers,
                body,
            });
        }
        Err(TransportError::RedirectRefused)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn rejects_insecure_origins_before_network() {
        let client = Transport::new();
        for url in [
            "http://www.wrike.com/api/v4",
            "https://www.wrike.com:8443/api/v4",
            "https://example.com/api/v4",
        ] {
            let request = Request::builder().uri(url).body(Bytes::new()).unwrap();
            assert!(matches!(
                client.send(request, &CancellationToken::new()).await,
                Err(TransportError::InvalidRequest)
            ));
        }
    }
}
