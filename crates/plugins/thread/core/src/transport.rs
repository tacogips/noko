//! Single-attempt HTTP transport for Threads calls.
use bytes::Bytes;
use http::{Request, StatusCode};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use tokio_util::sync::CancellationToken;

/// A request or response failed, with no provider data included in diagnostics.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("invalid Threads request")]
    InvalidRequest,
    #[error("Threads transport failed")]
    Transport,
    #[error("Threads request failed with status {0}")]
    Response(StatusCode),
}

/// Sends each request once and never follows redirects.
pub struct Transport(HttpxClient);
impl Default for Transport {
    fn default() -> Self {
        Self(HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            ..Default::default()
        }))
    }
}
impl Transport {
    /// Execute a single request, returning only successful bounded response data.
    pub async fn execute(
        &self,
        request: Request<Bytes>,
        cancel: &CancellationToken,
    ) -> Result<Vec<u8>, Error> {
        let response = self
            .0
            .execute(request, cancel)
            .await
            .map_err(|_| Error::Transport)?;
        let status = response.status();
        if !status.is_success() {
            return Err(Error::Response(status));
        }
        noko_httpx::read_body(response, 4 * 1024 * 1024)
            .await
            .map_err(|_| Error::Transport)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};
    #[tokio::test]
    async fn refuses_redirects_without_leaking_credentials() {
        for status in [302, 307] {
            let server = MockServer::start().await;
            Mock::given(path("/start"))
                .respond_with(ResponseTemplate::new(status).insert_header("Location", "/target"))
                .expect(1)
                .mount(&server)
                .await;
            Mock::given(path("/target"))
                .respond_with(ResponseTemplate::new(200))
                .expect(0)
                .mount(&server)
                .await;
            let request = Request::get(format!("{}/start?access_token=secret", server.uri()))
                .body(Bytes::new())
                .unwrap();
            let error = Transport::default()
                .execute(request, &CancellationToken::new())
                .await
                .unwrap_err();
            let stderr = format!("error: {error}\n");
            assert!(!stderr.contains("secret"));
            assert!(stderr.contains(&status.to_string()));
        }
    }
    #[tokio::test]
    async fn error_bodies_never_reach_stderr() {
        let server = MockServer::start().await;
        let body = r#"access_token=access/raw&client_secret=client/raw&input_token=input/raw access%2Fraw client%2Fraw input%2Fraw"#;
        Mock::given(path("/failure"))
            .respond_with(ResponseTemplate::new(400).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;
        let request = Request::get(format!(
            "{}/failure?access_token=access%2Fraw",
            server.uri()
        ))
        .body(Bytes::new())
        .unwrap();
        let error = Transport::default()
            .execute(request, &CancellationToken::new())
            .await
            .unwrap_err();
        let stderr = format!("error: {error}\n");
        for secret in [
            "access/raw",
            "client/raw",
            "input/raw",
            "access%2Fraw",
            "client%2Fraw",
            "input%2Fraw",
        ] {
            assert!(!stderr.contains(secret), "{stderr}");
        }
        assert!(stderr.contains("400"));
    }
}
