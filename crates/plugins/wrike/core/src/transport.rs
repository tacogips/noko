//! HTTP transport with explicit Wrike origin and redirect policy.
use crate::{RedirectDecision, Secret, redirect_decision};
use bytes::Bytes;
#[cfg(test)]
use http::Method;
use http::{
    HeaderMap, HeaderValue, Request, StatusCode,
    header::{ACCEPT, AUTHORIZATION, HOST, LOCATION},
};
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body, strip_redirect_headers,
};
use tokio_util::sync::CancellationToken;

const MAX_RESPONSE: u64 = 16 * 1024 * 1024;
const CURRENT_CONTACT_URL: &str = "https://www.wrike.com/api/v4/contacts?me=true";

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
        self.send_with_route(request, cancel, true, Ok).await
    }

    /// Read the authenticated contact once from the standard Wrike origin.
    ///
    /// The supplied credential must belong to `www.wrike.com`. This read does
    /// not follow redirects or select another region.
    pub async fn read_own_contact(
        &self,
        token: &Secret,
        cancel: &CancellationToken,
    ) -> Result<TransportResponse, TransportError> {
        self.read_own_contact_with_route(token, cancel, Ok).await
    }

    async fn read_own_contact_with_route(
        &self,
        token: &Secret,
        cancel: &CancellationToken,
        route: impl Fn(Request<Bytes>) -> Result<Request<Bytes>, TransportError>,
    ) -> Result<TransportResponse, TransportError> {
        let token = token.expose();
        if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_graphic()) {
            return Err(TransportError::InvalidRequest);
        }
        let header = zeroize::Zeroizing::new(format!("Bearer {token}"));
        let mut authorization = HeaderValue::from_bytes(header.as_bytes())
            .map_err(|_| TransportError::InvalidRequest)?;
        authorization.set_sensitive(true);
        drop(header);
        let request = Request::get(CURRENT_CONTACT_URL)
            .header(ACCEPT, "application/json")
            .header(AUTHORIZATION, authorization)
            .body(Bytes::new())
            .map_err(|_| TransportError::InvalidRequest)?;
        self.send_with_route(request, cancel, false, route).await
    }

    pub(crate) async fn send_with_route(
        &self,
        request: Request<Bytes>,
        cancel: &CancellationToken,
        follow_redirects: bool,
        route: impl Fn(Request<Bytes>) -> Result<Request<Bytes>, TransportError>,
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
        let mut origin = url.clone();
        origin.set_query(None);
        if !crate::auth::valid_origin(&origin) {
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
            let response = self.client.execute(route(outgoing)?, cancel).await?;
            if matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
                if !follow_redirects || !body.is_empty() {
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
    use serde_json::json;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path, query_param},
    };

    const FAKE_TOKEN: &str = "fake-offline-wrike-token";

    fn route_to_loopback(
        server: &MockServer,
    ) -> impl Fn(Request<Bytes>) -> Result<Request<Bytes>, TransportError> {
        let origin = server.uri();
        move |mut request| {
            assert_eq!(request.uri(), CURRENT_CONTACT_URL);
            assert_eq!(request.method(), Method::GET);
            assert!(request.body().is_empty());
            assert!(request.headers()[AUTHORIZATION].is_sensitive());
            let relative = request.uri().path_and_query().unwrap();
            *request.uri_mut() = format!("{origin}{relative}").parse().unwrap();
            Ok(request)
        }
    }

    #[tokio::test]
    async fn offline_own_contact_uses_invented_provider_data_and_fake_auth() {
        let server = MockServer::start().await;
        let fixture = json!({
            "kind": "contacts",
            "data": [{
                "id": "MOCK0012",
                "firstName": "Fabricated",
                "lastName": "Fixture",
                "type": "Person",
                "me": true,
                "profiles": [{
                    "accountId": "MOCK0099",
                    "email": "invented-user@wrike-fixture.invalid"
                }]
            }]
        });
        Mock::given(method("GET"))
            .and(path("/api/v4/contacts"))
            .and(query_param("me", "true"))
            .and(header("authorization", "Bearer fake-offline-wrike-token"))
            .respond_with(ResponseTemplate::new(200).set_body_json(&fixture))
            .expect(1)
            .mount(&server)
            .await;

        let response = Transport::new()
            .read_own_contact_with_route(
                &Secret::new(FAKE_TOKEN.into()),
                &CancellationToken::new(),
                route_to_loopback(&server),
            )
            .await
            .unwrap();
        assert_eq!(response.status, StatusCode::OK);
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&response.body).unwrap(),
            fixture
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }

    #[tokio::test]
    async fn offline_own_contact_refuses_redirects_and_does_not_retry_failures() {
        for status in [307, 429, 503] {
            let server = MockServer::start().await;
            Mock::given(method("GET"))
                .and(path("/api/v4/contacts"))
                .and(query_param("me", "true"))
                .respond_with(
                    ResponseTemplate::new(status)
                        .insert_header("location", "/unrequested-offline-target")
                        .set_body_json(json!({"error":"invented_fixture_error"})),
                )
                .expect(1)
                .mount(&server)
                .await;

            let response = Transport::new()
                .read_own_contact_with_route(
                    &Secret::new(FAKE_TOKEN.into()),
                    &CancellationToken::new(),
                    route_to_loopback(&server),
                )
                .await;
            if status == 307 {
                assert!(matches!(response, Err(TransportError::RedirectRefused)));
            } else {
                assert_eq!(response.unwrap().status.as_u16(), status);
            }
            assert_eq!(server.received_requests().await.unwrap().len(), 1);
        }
    }

    #[tokio::test]
    async fn rejects_insecure_origins_before_network() {
        let client = Transport::new();
        for url in [
            "http://www.wrike.com/api/v4",
            "http://example.com/api/v4",
            "http://localhost/api/v4",
        ] {
            let request = Request::builder().uri(url).body(Bytes::new()).unwrap();
            assert!(matches!(
                client.send(request, &CancellationToken::new()).await,
                Err(TransportError::InvalidRequest)
            ));
        }
    }
}
