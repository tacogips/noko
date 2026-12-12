//! Staged media upload using host-admitted, pinned inputs.
use crate::media::{AttachmentInput, preflight_attachments};
use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_x_core::error::XErrorCode;
use serde_json::{Value, json};
use std::{path::Path, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

/// Upload admitted media using bearer authorization. No stage is retried.
pub async fn upload_bearer(
    attachments: &[AttachmentInput],
    roots: Option<&str>,
    base: &str,
    token: &str,
    timeout: Duration,
    direct_message: bool,
) -> Result<Vec<String>, XErrorCode> {
    upload_inner(
        attachments,
        roots,
        base,
        token,
        None,
        timeout,
        direct_message,
    )
    .await
}

/// Upload DM media with OAuth1-signed v2 requests.
pub async fn upload_oauth1(
    attachments: &[AttachmentInput],
    roots: Option<&str>,
    base: &str,
    credentials: &crate::oauth1::Credentials,
    timeout: Duration,
) -> Result<Vec<String>, XErrorCode> {
    upload_inner(
        attachments,
        roots,
        base,
        "",
        Some(credentials),
        timeout,
        true,
    )
    .await
}

async fn upload_inner(
    attachments: &[AttachmentInput],
    roots: Option<&str>,
    base: &str,
    token: &str,
    credentials: Option<&crate::oauth1::Credentials>,
    timeout: Duration,
    direct_message: bool,
) -> Result<Vec<String>, XErrorCode> {
    let mut files = preflight_attachments(attachments, roots)?;
    let base = noko_httpx::validate_endpoint(base).map_err(|_| XErrorCode::ValidationError)?;
    let host = base.host_str().ok_or(XErrorCode::ValidationError)?;
    if !((base.scheme() == "https" && host == "api.x.com" && base.port().is_none())
        || (base.scheme() == "http" && crate::is_loopback_origin(&base)))
        || !base.username().is_empty()
        || base.password().is_some()
        || base.query().is_some()
        || base.fragment().is_some()
        || (credentials.is_none() && token.trim().is_empty())
        || timeout.is_zero()
    {
        return Err(XErrorCode::ValidationError);
    }
    let mut ids = Vec::with_capacity(files.len());
    for (item, file) in attachments.iter().zip(&mut files) {
        let ext = Path::new(&item.file_path)
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let mime = match ext.as_str() {
            "png" => "image/png",
            "jpg" | "jpeg" => "image/jpeg",
            "webp" => "image/webp",
            "gif" => "image/gif",
            "mp4" => "video/mp4",
            "mov" => "video/quicktime",
            "webm" => "video/webm",
            _ => return Err(XErrorCode::ValidationError),
        };
        let prefix = if direct_message { "dm" } else { "tweet" };
        let category = format!("{prefix}_{}", item.kind);
        let mut transport = crate::upload::V2Transport {
            base: &base,
            token,
            credentials,
            timeout,
            category: &category,
            mime,
            max_poll_delay_secs: if direct_message {
                60
            } else {
                crate::upload::MAX_POLL_DELAY_SECS
            },
        };
        let id = crate::upload::upload_chunked(
            &mut file.reader,
            &mut transport,
            file.size,
            mime,
            crate::upload::DEFAULT_UPLOAD_LIMIT,
            crate::upload::MAX_SEGMENT_BYTES,
        )
        .await?;
        if !direct_message && let Some(alt) = &item.alt_text {
            let body = json!({"id":id,"metadata":{"alt_text":{"text":alt}}});
            json_request(
                &base,
                token,
                credentials,
                timeout,
                "POST",
                "/2/media/metadata",
                Some(&body),
            )
            .await?;
        }
        ids.push(id);
    }
    Ok(ids)
}

pub(crate) fn provider_id(value: &Value) -> Option<String> {
    let id = match value {
        Value::String(value) => value.clone(),
        Value::Number(value) => value.as_u64()?.to_string(),
        _ => return None,
    };
    (!id.is_empty() && id.bytes().all(|byte| byte.is_ascii_digit())).then_some(id)
}

pub(crate) async fn json_request(
    base: &Url,
    token: &str,
    credentials: Option<&crate::oauth1::Credentials>,
    timeout: Duration,
    method: &str,
    path: &str,
    body: Option<&Value>,
) -> Result<Value, XErrorCode> {
    let data = body
        .map(|value| {
            let mut value = value.clone();
            value.sort_all_objects();
            serde_json::to_vec(&value)
        })
        .transpose()
        .map_err(|_| XErrorCode::InternalError)?
        .unwrap_or_default();
    request(
        base,
        token,
        credentials,
        timeout,
        method,
        path,
        (data, body.map(|_| "application/json")),
    )
    .await
}

pub(crate) async fn request(
    base: &Url,
    token: &str,
    credentials: Option<&crate::oauth1::Credentials>,
    timeout: Duration,
    method: &str,
    path: &str,
    payload: (Vec<u8>, Option<&str>),
) -> Result<Value, XErrorCode> {
    let (body, content_type) = payload;
    if let Some(credentials) = credentials {
        let (path, query) = path
            .split_once('?')
            .map_or((path, Vec::new()), |(path, query)| {
                (
                    path,
                    form_urlencoded::parse(query.as_bytes())
                        .map(|(key, value)| (key.into_owned(), value.into_owned()))
                        .collect::<Vec<_>>(),
                )
            });
        let query: Vec<_> = query
            .iter()
            .map(|(key, value)| (key.as_str(), value.as_str()))
            .collect();
        return crate::oauth1::request(
            base.as_str(),
            credentials,
            timeout,
            method,
            path,
            (&query, &[]),
            (content_type, body),
        )
        .await;
    }
    let url = base.join(path).map_err(|_| XErrorCode::ValidationError)?;
    let mut builder = http::Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, format!("Bearer {token}"));
    if let Some(value) = content_type {
        builder = builder.header(http::header::CONTENT_TYPE, value);
    }
    let outbound = builder
        .body(Bytes::from(body))
        .map_err(|_| XErrorCode::ValidationError)?;
    let client = HttpxClient::new(ClientOptions {
        timeout: Some(timeout),
        header_timeout: Some(timeout),
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    let operation = async {
        let response = client
            .execute(outbound, &CancellationToken::new())
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?;
        if !response.status().is_success() {
            return Err(match response.status().as_u16() {
                401 => XErrorCode::AuthInvalid,
                403 => XErrorCode::PermissionDenied,
                404 => XErrorCode::ResourceNotFound,
                409 => XErrorCode::Conflict,
                429 => XErrorCode::RateLimited,
                _ => XErrorCode::UpstreamFailure,
            });
        }
        let bytes = read_body(response, 1024 * 1024)
            .await
            .map_err(|_| XErrorCode::UpstreamFailure)?;
        if bytes.is_empty() {
            Ok(json!({}))
        } else {
            serde_json::from_slice(&bytes).map_err(|_| XErrorCode::UpstreamFailure)
        }
    };
    tokio::time::timeout(timeout, operation)
        .await
        .map_err(|_| XErrorCode::NetworkFailure)?
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    #[tokio::test]
    async fn uploads_through_stages_with_alt_text() {
        let server = MockServer::start().await;
        for (url, body) in [
            ("/2/media/upload/initialize", json!({"data":{"id":"123"}})),
            ("/2/media/upload/123/append", json!({})),
            (
                "/2/media/upload/123/finalize",
                json!({"data":{"processing_info":{"state":"succeeded"}}}),
            ),
            ("/2/media/metadata", json!({})),
        ] {
            Mock::given(method("POST"))
                .and(path(url))
                .respond_with(ResponseTemplate::new(200).set_body_json(body))
                .expect(1)
                .mount(&server)
                .await;
        }
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let path = root.join("a.png");
        std::fs::write(&path, b"sample").unwrap();
        let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
        let input = AttachmentInput {
            kind: "image".into(),
            file_path: path.to_str().unwrap().into(),
            alt_text: Some("description".into()),
        };
        assert_eq!(
            upload_bearer(
                &[input],
                Some(&roots),
                &server.uri(),
                "synthetic",
                Duration::from_secs(5),
                false
            )
            .await
            .unwrap(),
            ["123"]
        );
    }

    #[tokio::test]
    async fn init_failure_stops_further_stages() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/media/upload/initialize"))
            .respond_with(ResponseTemplate::new(500))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let path = root.join("a.png");
        std::fs::write(&path, b"sample").unwrap();
        let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
        let input = AttachmentInput {
            kind: "image".into(),
            file_path: path.to_str().unwrap().into(),
            alt_text: None,
        };
        assert!(
            upload_bearer(
                &[input],
                Some(&roots),
                &server.uri(),
                "synthetic",
                Duration::from_secs(5),
                false
            )
            .await
            .is_err()
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }

    #[tokio::test]
    async fn each_upload_stage_failure_stops_later_requests() {
        for failed_stage in 0..4 {
            let server = MockServer::start().await;
            let stages = [
                (
                    "POST",
                    "/2/media/upload/initialize",
                    json!({"data":{"id":"123"}}),
                ),
                ("POST", "/2/media/upload/123/append", json!({})),
                (
                    "POST",
                    "/2/media/upload/123/finalize",
                    json!({"data":{"processing_info":{"state":"pending","check_after_secs":1}}}),
                ),
                (
                    "GET",
                    "/2/media/upload",
                    json!({"data":{"processing_info":{"state":"succeeded"}}}),
                ),
                ("POST", "/2/media/metadata", json!({})),
            ];
            for (index, (verb, url, body)) in stages.into_iter().enumerate() {
                let status = if index == failed_stage + 1 { 500 } else { 200 };
                Mock::given(method(verb))
                    .and(path(url))
                    .respond_with(ResponseTemplate::new(status).set_body_json(body))
                    .mount(&server)
                    .await;
            }
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().canonicalize().unwrap();
            let file = root.join("a.png");
            std::fs::write(&file, b"sample").unwrap();
            let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
            let input = AttachmentInput {
                kind: "image".into(),
                file_path: file.to_str().unwrap().into(),
                alt_text: Some("description".into()),
            };
            assert!(
                upload_bearer(
                    &[input],
                    Some(&roots),
                    &server.uri(),
                    "synthetic",
                    Duration::from_secs(5),
                    false
                )
                .await
                .is_err()
            );
            assert_eq!(
                server.received_requests().await.unwrap().len(),
                failed_stage + 2
            );
        }
    }

    #[tokio::test]
    async fn duplicate_preflight_sends_no_requests() {
        let server = MockServer::start().await;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("a.png");
        let alias = root.join("b.png");
        std::fs::write(&file, b"sample").unwrap();
        std::fs::hard_link(&file, &alias).unwrap();
        let roots = serde_json::to_string(&[root.to_str().unwrap()]).unwrap();
        let inputs: Vec<_> = [&file, &alias]
            .iter()
            .map(|path| AttachmentInput {
                kind: "image".into(),
                file_path: path.to_str().unwrap().into(),
                alt_text: None,
            })
            .collect();
        assert!(
            upload_bearer(
                &inputs,
                Some(&roots),
                &server.uri(),
                "synthetic",
                Duration::from_secs(5),
                false
            )
            .await
            .is_err()
        );
        assert!(server.received_requests().await.unwrap().is_empty());
    }
}
