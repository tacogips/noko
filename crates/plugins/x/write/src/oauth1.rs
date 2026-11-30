//! OAuth 1.0a signing and attachment transport.
use crate::media::{AttachmentInput, preflight_attachments};
use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_x_core::{
    auth::{encode_request_query, oauth1_signature, percent_encode},
    error::XErrorCode,
};
use serde_json::{Value, json};
use std::{
    io::Read,
    path::Path,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio_util::sync::CancellationToken;
use url::Url;

/// Credentials are never logged or included in diagnostics.
pub struct Credentials {
    pub consumer_key: String,
    pub consumer_secret: String,
    pub access_token: String,
    pub access_secret: String,
}

/// Query and form parameters included in OAuth1 request signing.
pub type SigningParameters<'a> = (&'a [(&'a str, &'a str)], &'a [(&'a str, &'a str)]);

/// Send an OAuth1-authenticated request without redirects or retries.
pub async fn request(
    base: &str,
    creds: &Credentials,
    timeout: Duration,
    method: &str,
    path: &str,
    parameters: SigningParameters<'_>,
    payload: (Option<&str>, Vec<u8>),
) -> Result<Value, XErrorCode> {
    let (query, form) = parameters;
    let (content_type, body) = payload;
    let base = Url::parse(base).map_err(|_| XErrorCode::ValidationError)?;
    let host = base.host_str().ok_or(XErrorCode::ValidationError)?;
    if !((base.scheme() == "https"
        && matches!(host, "api.x.com" | "upload.twitter.com")
        && base.port().is_none())
        || (base.scheme() == "http"
            && host
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())))
        || !base.username().is_empty()
        || base.password().is_some()
        || base.query().is_some()
        || base.fragment().is_some()
        || timeout.is_zero()
        || [
            &creds.consumer_key,
            &creds.consumer_secret,
            &creds.access_token,
            &creds.access_secret,
        ]
        .iter()
        .any(|s| s.trim().is_empty())
    {
        return Err(XErrorCode::ValidationError);
    }
    if !path.starts_with('/') || path.contains(['?', '#', '\\']) {
        return Err(XErrorCode::ValidationError);
    }
    let mut url = base.join(path).map_err(|_| XErrorCode::ValidationError)?;
    let base_uri = url.as_str().to_owned();
    if !query.is_empty() {
        url.set_query(Some(&encode_request_query(query)));
    }
    let nonce = uuid::Uuid::new_v4().simple().to_string();
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| XErrorCode::InternalError)?
        .as_secs()
        .to_string();
    let oauth = [
        ("oauth_consumer_key", creds.consumer_key.as_str()),
        ("oauth_nonce", nonce.as_str()),
        ("oauth_signature_method", "HMAC-SHA1"),
        ("oauth_timestamp", timestamp.as_str()),
        ("oauth_token", creds.access_token.as_str()),
        ("oauth_version", "1.0"),
    ];
    let mut parameters = oauth.to_vec();
    parameters.extend_from_slice(query);
    parameters.extend_from_slice(form);
    let signature = oauth1_signature(
        method,
        &base_uri,
        &parameters,
        &creds.consumer_secret,
        &creds.access_secret,
    );
    let mut header = String::from("OAuth ");
    let signature_pair = ("oauth_signature", signature.as_str());
    for (i, (name, value)) in oauth
        .iter()
        .chain(std::iter::once(&signature_pair))
        .enumerate()
    {
        if i > 0 {
            header.push_str(", ");
        }
        header.push_str(&format!(
            "{}=\"{}\"",
            percent_encode(name),
            percent_encode(value)
        ));
    }
    let mut builder = http::Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(http::header::AUTHORIZATION, header);
    if let Some(kind) = content_type {
        builder = builder.header(http::header::CONTENT_TYPE, kind);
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

/// Upload post attachments with OAuth1's legacy chunked media API.
pub async fn upload_posts(
    inputs: &[AttachmentInput],
    roots: Option<&str>,
    base: &str,
    creds: &Credentials,
    timeout: Duration,
) -> Result<Vec<String>, XErrorCode> {
    let mut files = preflight_attachments(inputs, roots)?;
    let mut ids = Vec::with_capacity(files.len());
    for (input, file) in inputs.iter().zip(&mut files) {
        let ext = Path::new(&input.file_path)
            .extension()
            .and_then(|x| x.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let mime = match ext.as_str() {
            "png" => "image/png",
            "webp" => "image/webp",
            "jpg" | "jpeg" => "image/jpeg",
            "gif" => "image/gif",
            "mp4" => "video/mp4",
            "mov" => "video/quicktime",
            "webm" => "video/webm",
            _ => return Err(XErrorCode::ValidationError),
        };
        let category = match input.kind.as_str() {
            "gif" => "TweetGif",
            "video" => "TweetVideo",
            _ => "TweetImage",
        };
        let size = file.size.to_string();
        let form = [
            ("command", "INIT"),
            ("total_bytes", size.as_str()),
            ("media_type", mime),
            ("media_category", category),
        ];
        let mut response = request(
            base,
            creds,
            timeout,
            "POST",
            "/1.1/media/upload.json",
            (&[], &form),
            (
                Some("application/x-www-form-urlencoded"),
                encode_request_query(&form).into_bytes(),
            ),
        )
        .await?;
        let id = response
            .get("media_id_string")
            .or_else(|| response.get("media_id"))
            .and_then(crate::attachments::provider_id)
            .ok_or(XErrorCode::UpstreamFailure)?;
        let mut left = file.size;
        let mut index = 0_u32;
        while left > 0 {
            let n =
                usize::try_from(left.min(1024 * 1024)).map_err(|_| XErrorCode::ValidationError)?;
            let mut data = vec![0; n];
            file.reader
                .read_exact(&mut data)
                .map_err(|_| XErrorCode::ValidationError)?;
            let boundary = format!("noko-{}", uuid::Uuid::new_v4().simple());
            if data
                .windows(boundary.len())
                .any(|v| v == boundary.as_bytes())
            {
                return Err(XErrorCode::ValidationError);
            }
            let mut body = format!("--{boundary}\r\nContent-Disposition: form-data; name=\"command\"\r\n\r\nAPPEND\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media_id\"\r\n\r\n{id}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"segment_index\"\r\n\r\n{index}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"media\"\r\nContent-Type: {mime}\r\n\r\n").into_bytes();
            body.extend_from_slice(&data);
            body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
            request(
                base,
                creds,
                timeout,
                "POST",
                "/1.1/media/upload.json",
                (&[], &[]),
                (
                    Some(&format!("multipart/form-data; boundary={boundary}")),
                    body,
                ),
            )
            .await?;
            left -= n as u64;
            index = index.checked_add(1).ok_or(XErrorCode::ValidationError)?;
        }
        let form = [("command", "FINALIZE"), ("media_id", id.as_str())];
        response = request(
            base,
            creds,
            timeout,
            "POST",
            "/1.1/media/upload.json",
            (&[], &form),
            (
                Some("application/x-www-form-urlencoded"),
                encode_request_query(&form).into_bytes(),
            ),
        )
        .await?;
        for attempt in 0..=10 {
            let Some(info) = response.get("processing_info") else {
                break;
            };
            match info.get("state").and_then(Value::as_str) {
                Some("succeeded") => break,
                Some("pending" | "in_progress") if attempt < 10 => {
                    let delay = info
                        .get("check_after_secs")
                        .and_then(Value::as_u64)
                        .unwrap_or(1)
                        .clamp(1, 5);
                    tokio::time::sleep(Duration::from_secs(delay)).await;
                    let query = [("command", "STATUS"), ("media_id", id.as_str())];
                    response = request(
                        base,
                        creds,
                        timeout,
                        "GET",
                        "/1.1/media/upload.json",
                        (&query, &[]),
                        (None, vec![]),
                    )
                    .await?;
                }
                _ => return Err(XErrorCode::UpstreamFailure),
            }
        }
        if let Some(alt) = &input.alt_text {
            let data = serde_json::to_vec(&json!({"media_id":id,"alt_text":{"text":alt}}))
                .map_err(|_| XErrorCode::InternalError)?;
            request(
                base,
                creds,
                timeout,
                "POST",
                "/1.1/media/metadata/create.json",
                (&[], &[]),
                (Some("application/json"), data),
            )
            .await?;
        }
        ids.push(id);
    }
    Ok(ids)
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{body_string_contains, method, path},
    };

    #[tokio::test]
    async fn failures_stop_later_oauth1_stages_and_sign_wire_parameters() {
        for failure in 0..5 {
            let server = MockServer::start().await;
            for (index, command) in ["INIT", "APPEND", "FINALIZE"].into_iter().enumerate() {
                let template = if index == failure {
                    ResponseTemplate::new(500)
                } else {
                    match index {
                        0 => ResponseTemplate::new(200)
                            .set_body_json(json!({"media_id_string":"123"})),
                        2 => ResponseTemplate::new(200).set_body_json(
                            json!({"processing_info":{"state":"pending","check_after_secs":1}}),
                        ),
                        _ => ResponseTemplate::new(204),
                    }
                };
                Mock::given(method("POST"))
                    .and(path("/1.1/media/upload.json"))
                    .and(body_string_contains(command))
                    .respond_with(template)
                    .mount(&server)
                    .await;
            }
            Mock::given(method("GET"))
                .and(path("/1.1/media/upload.json"))
                .respond_with(if failure == 3 {
                    ResponseTemplate::new(500)
                } else {
                    ResponseTemplate::new(200)
                        .set_body_json(json!({"processing_info":{"state":"succeeded"}}))
                })
                .mount(&server)
                .await;
            Mock::given(method("POST"))
                .and(path("/1.1/media/metadata/create.json"))
                .respond_with(if failure == 4 {
                    ResponseTemplate::new(500)
                } else {
                    ResponseTemplate::new(200)
                })
                .mount(&server)
                .await;
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().canonicalize().unwrap();
            let file = root.join("a.png");
            std::fs::write(&file, b"sample").unwrap();
            let roots = json!([root]).to_string();
            let inputs = [AttachmentInput {
                kind: "image".into(),
                file_path: file.to_str().unwrap().into(),
                alt_text: Some("description".into()),
            }];
            let creds = Credentials {
                consumer_key: "ck".into(),
                consumer_secret: "cs".into(),
                access_token: "at".into(),
                access_secret: "as".into(),
            };
            assert!(
                upload_posts(
                    &inputs,
                    Some(&roots),
                    &server.uri(),
                    &creds,
                    Duration::from_secs(5)
                )
                .await
                .is_err()
            );
            let requests = server.received_requests().await.unwrap();
            assert_eq!(requests.len(), failure + 1);
            for request in requests {
                let header = request
                    .headers
                    .get("authorization")
                    .unwrap()
                    .to_str()
                    .unwrap()
                    .strip_prefix("OAuth ")
                    .unwrap();
                let mut pairs: Vec<(String, String)> = header
                    .split(", ")
                    .map(|pair| {
                        let (name, value) = pair.split_once('=').unwrap();
                        let value = value.trim_matches('"');
                        let decode = |v: &str| {
                            form_urlencoded::parse(format!("v={v}").as_bytes())
                                .next()
                                .unwrap()
                                .1
                                .into_owned()
                        };
                        (decode(name), decode(value))
                    })
                    .collect();
                let signature_index = pairs
                    .iter()
                    .position(|(key, _)| key == "oauth_signature")
                    .unwrap();
                let signature = pairs.remove(signature_index).1;
                pairs.extend(
                    request
                        .url
                        .query_pairs()
                        .map(|(k, v)| (k.into_owned(), v.into_owned())),
                );
                if request.headers.get("content-type").is_some_and(|value| {
                    value
                        .to_str()
                        .unwrap()
                        .starts_with("application/x-www-form-urlencoded")
                }) {
                    pairs.extend(
                        form_urlencoded::parse(&request.body)
                            .map(|(k, v)| (k.into_owned(), v.into_owned())),
                    );
                }
                let refs: Vec<_> = pairs
                    .iter()
                    .map(|(k, v)| (k.as_str(), v.as_str()))
                    .collect();
                let base = format!("{}{}", server.uri(), request.url.path());
                assert_eq!(
                    signature,
                    oauth1_signature(request.method.as_str(), &base, &refs, "cs", "as")
                );
            }
        }
    }
}
