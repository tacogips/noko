#![forbid(unsafe_code)]
//! Single-dispatch REST requests.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use bytes::Bytes;
use http::{
    HeaderMap, HeaderName, HeaderValue, Method, Request, Response, StatusCode,
    header::AUTHORIZATION,
};
use std::error::Error;
use url::Url;

/// Authentication added only if the caller has not set the corresponding header.
pub enum Auth<'a> {
    None,
    Bearer(&'a str),
    Basic(&'a str, &'a str),
    ApiKey(&'a HeaderName, &'a str),
}

/// Insert configured authentication, preserving an existing user header.
pub fn apply_auth(
    headers: &mut HeaderMap,
    auth: Auth<'_>,
) -> Result<(), http::header::InvalidHeaderValue> {
    let (name, value) = match auth {
        Auth::None => return Ok(()),
        Auth::Bearer(token) => (AUTHORIZATION, format!("Bearer {token}")),
        Auth::Basic(user, password) => (
            AUTHORIZATION,
            format!("Basic {}", STANDARD.encode(format!("{user}:{password}"))),
        ),
        Auth::ApiKey(name, value) => (name.clone(), value.to_owned()),
    };
    if !headers.contains_key(&name) {
        headers.insert(name, HeaderValue::from_str(&value)?);
    }
    Ok(())
}

/// HTTP error statuses affect the exit code only when explicitly requested.
#[must_use]
pub fn exit_code(status: StatusCode, fail_on_http_error: bool) -> i32 {
    if fail_on_http_error && (status.is_client_error() || status.is_server_error()) {
        5
    } else {
        0
    }
}

/// Execute exactly one request. Redirect responses are refused and never replayed.
pub async fn dispatch(
    url: &Url,
    method: Method,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>> {
    dispatch_with_context(
        url,
        method,
        headers,
        body,
        noko_plugin_web_core::ssrf::ExecContext::WorkflowPlugin,
        false,
    )
    .await
}

/// Execute one request, allowing private hosts only with an explicit standalone opt-in.
pub async fn dispatch_with_context(
    url: &Url,
    method: Method,
    headers: HeaderMap,
    body: Bytes,
    context: noko_plugin_web_core::ssrf::ExecContext,
    allow_private: bool,
) -> Result<Response<Vec<u8>>, Box<dyn Error + Send + Sync>> {
    let mut request = Request::builder().method(method).body(body)?;
    *request.headers_mut() = headers;
    let response = noko_plugin_web_core::transport::send_standalone(
        url,
        request,
        16 * 1024 * 1024,
        context,
        allow_private,
    )
    .await?;
    if response.status().is_redirection() {
        return Err(
            std::io::Error::new(std::io::ErrorKind::InvalidData, "redirect refused").into(),
        );
    }
    Ok(response)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[test]
    fn status_and_auth() {
        assert_eq!(exit_code(StatusCode::UNPROCESSABLE_ENTITY, false), 0);
        assert_eq!(exit_code(StatusCode::UNPROCESSABLE_ENTITY, true), 5);
        let mut headers = HeaderMap::new();
        headers.insert(AUTHORIZATION, HeaderValue::from_static("custom"));
        apply_auth(&mut headers, Auth::Bearer("secret")).unwrap();
        assert_eq!(headers[AUTHORIZATION], "custom");
    }

    #[tokio::test]
    async fn standalone_dispatches_once_and_refuses_redirects() {
        for status in [422, 307] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = Url::parse(&format!("http://{}/", listener.local_addr().unwrap())).unwrap();
            let server = tokio::spawn(async move {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = [0; 4096];
                let _ = stream.read(&mut request).await.unwrap();
                let response = format!(
                    "HTTP/1.1 {status} Test\r\nContent-Length: 0\r\nLocation: /other\r\nConnection: close\r\n\r\n"
                );
                stream.write_all(response.as_bytes()).await.unwrap();
                assert!(
                    tokio::time::timeout(std::time::Duration::from_millis(100), listener.accept())
                        .await
                        .is_err()
                );
            });
            let result = dispatch_with_context(
                &url,
                Method::POST,
                HeaderMap::new(),
                Bytes::from_static(b"body"),
                noko_plugin_web_core::ssrf::ExecContext::StandaloneCli {
                    allow_private: true,
                },
                true,
            )
            .await;
            if status == 422 {
                let response = result.unwrap();
                assert_eq!(exit_code(response.status(), false), 0);
                assert_eq!(exit_code(response.status(), true), 5);
            } else {
                assert!(result.is_err());
            }
            server.await.unwrap();
        }
    }
}
