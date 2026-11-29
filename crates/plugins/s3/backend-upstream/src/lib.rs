#![forbid(unsafe_code)]

use bytes::Bytes;
use http::{Request, Response, StatusCode, header};
use hyper::body::Incoming;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use noko_plugin_s3_config::UpstreamBackendConfig;
use noko_plugin_s3_core::{
    Backend, BackendError, BackendFuture, BackendKind, BucketName, ByteRange, Capability,
    EntityTag, GetObjectResult, ListPage, ListRequest, ObjectKey, ObjectMetadata, PutObjectRequest,
    ReadConditions, UpstreamCredentials,
};
use noko_plugin_s3_sigv4::{SigningRequest, sign_upstream_request};
use rustls_pki_types::{CertificateDer, pem::PemObject};
use std::{io::Write, os::unix::fs::OpenOptionsExt, path::PathBuf, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

/// S3-compatible remote storage with explicit credentials and bounded reads.
pub struct UpstreamBackend {
    config: UpstreamBackendConfig,
    credentials: UpstreamCredentials,
    endpoint: Url,
    client: HttpxClient,
    max_xml_bytes: usize,
    max_object_bytes: u64,
}

struct StagedFile(PathBuf);
impl Drop for StagedFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

impl UpstreamBackend {
    pub fn new(
        config: UpstreamBackendConfig,
        credentials: UpstreamCredentials,
        max_xml_bytes: usize,
        max_object_bytes: u64,
    ) -> Result<Self, BackendError> {
        let endpoint = Url::parse(&config.endpoint).map_err(|_| BackendError::InvalidArgument)?;
        if !matches!(endpoint.scheme(), "https" | "http")
            || endpoint.host_str().is_none()
            || !endpoint.username().is_empty()
            || endpoint.password().is_some()
            || endpoint.query().is_some()
            || endpoint.fragment().is_some()
            || max_xml_bytes == 0
            || max_object_bytes == 0
        {
            return Err(BackendError::InvalidArgument);
        }
        if endpoint.scheme() == "http"
            && !endpoint
                .host_str()
                .and_then(|host| host.parse::<std::net::IpAddr>().ok())
                .is_some_and(|ip| ip.is_loopback())
        {
            return Err(BackendError::InvalidArgument);
        }
        noko_fsafe::ensure_private_dir(
            &config.staging_dir,
            &noko_fsafe::PrivateDirOptions::default(),
        )
        .map_err(|_| BackendError::InvalidArgument)?;
        let tls_config = if let Some(path) = &config.ca_cert_path {
            let mut roots = rustls::RootCertStore::empty();
            let mut count = 0;
            for certificate in
                CertificateDer::pem_file_iter(path).map_err(|_| BackendError::InvalidArgument)?
            {
                roots
                    .add(certificate.map_err(|_| BackendError::InvalidArgument)?)
                    .map_err(|_| BackendError::InvalidArgument)?;
                count += 1;
            }
            if count == 0 {
                return Err(BackendError::InvalidArgument);
            }
            Some(Arc::new(
                rustls::ClientConfig::builder()
                    .with_root_certificates(roots)
                    .with_no_client_auth(),
            ))
        } else {
            None
        };
        let client = HttpxClient::new(ClientOptions {
            redirect: RedirectPolicy::RefuseRedirects,
            tls_config,
            timeout: Some(Duration::from_secs(60)),
            header_timeout: Some(Duration::from_secs(15)),
            ..Default::default()
        });
        Ok(Self {
            config,
            credentials,
            endpoint,
            client,
            max_xml_bytes,
            max_object_bytes,
        })
    }

    fn url(
        &self,
        bucket: Option<&BucketName>,
        key: Option<&ObjectKey>,
        query: &[(String, String)],
    ) -> Result<Url, BackendError> {
        let mut url = self.endpoint.clone();
        {
            let mut segments = url
                .path_segments_mut()
                .map_err(|_| BackendError::InvalidArgument)?;
            segments.pop_if_empty();
            if let Some(bucket) = bucket {
                segments.push(bucket.as_str());
            }
            if let Some(key) = key {
                for part in key.as_str().split('/') {
                    segments.push(part);
                }
            }
        }
        if !query.is_empty() {
            let mut pairs = url.query_pairs_mut();
            for (key, value) in query {
                pairs.append_pair(key, value);
            }
        }
        if let Some(query) = url.query().map(|query| query.replace('+', "%20")) {
            url.set_query(Some(&query));
        }
        Ok(url)
    }

    async fn request(
        &self,
        method: http::Method,
        url: Url,
        body: Vec<u8>,
        extra: Vec<(http::header::HeaderName, String)>,
    ) -> Result<Response<Incoming>, BackendError> {
        let host = match url.port() {
            Some(port) => format!(
                "{}:{port}",
                url.host_str().ok_or(BackendError::InvalidArgument)?
            ),
            None => url
                .host_str()
                .ok_or(BackendError::InvalidArgument)?
                .to_owned(),
        };
        let date = chrono::Utc::now().format("%Y%m%dT%H%M%SZ").to_string();
        let digest = ring::digest::digest(&ring::digest::SHA256, &body);
        let hash: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
        let signing = SigningRequest {
            method: method.to_string(),
            raw_path: url.path().to_owned(),
            raw_query: url.query().unwrap_or("").to_owned(),
            headers: vec![
                ("host".into(), host.clone()),
                ("x-amz-date".into(), date.clone()),
                ("x-amz-content-sha256".into(), hash.clone()),
            ],
        };
        let auth = sign_upstream_request(&signing, &self.credentials, &self.config.region)
            .map_err(|_| BackendError::Internal)?;
        let mut builder = Request::builder()
            .method(method)
            .uri(url.as_str())
            .header(header::HOST, host)
            .header("x-amz-date", date)
            .header("x-amz-content-sha256", hash)
            .header(header::AUTHORIZATION, auth)
            .header(header::CONTENT_LENGTH, body.len());
        for (name, value) in extra {
            builder = builder.header(name, value);
        }
        let request = builder
            .body(Bytes::from(body))
            .map_err(|_| BackendError::InvalidArgument)?;
        let response = self
            .client
            .execute(request, &CancellationToken::new())
            .await
            .map_err(|_| BackendError::Unavailable)?;
        match response.status() {
            status if status.is_success() => Ok(response),
            StatusCode::NOT_FOUND => Err(BackendError::NoSuchKey),
            StatusCode::FORBIDDEN | StatusCode::UNAUTHORIZED => Err(BackendError::AccessDenied),
            StatusCode::PRECONDITION_FAILED => Err(BackendError::PreconditionFailed),
            StatusCode::NOT_MODIFIED => Err(BackendError::NotModified),
            StatusCode::RANGE_NOT_SATISFIABLE => Err(BackendError::InvalidRange),
            status if status.is_redirection() => Err(BackendError::Unavailable),
            _ => Err(BackendError::Internal),
        }
    }
    fn metadata(
        key: &ObjectKey,
        response: &Response<Incoming>,
    ) -> Result<ObjectMetadata, BackendError> {
        let size = response
            .headers()
            .get(header::CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.parse().ok())
            .ok_or(BackendError::Internal)?;
        let etag = response
            .headers()
            .get(header::ETAG)
            .map(|v| {
                v.to_str()
                    .map_err(|_| BackendError::Internal)
                    .and_then(EntityTag::parse)
            })
            .transpose()?;
        Ok(ObjectMetadata {
            key: key.clone(),
            size,
            etag,
            version: None,
        })
    }
    fn conditions(conditions: &ReadConditions) -> Vec<(http::header::HeaderName, String)> {
        let mut result = Vec::new();
        if let Some(value) = &conditions.if_match {
            result.push((header::IF_MATCH, value.as_str().to_owned()));
        }
        if let Some(value) = &conditions.if_none_match {
            result.push((header::IF_NONE_MATCH, value.as_str().to_owned()));
        }
        result
    }
}

impl Backend for UpstreamBackend {
    fn kind(&self) -> BackendKind {
        BackendKind::S3
    }
    fn capabilities(&self) -> Vec<Capability> {
        vec![
            Capability::RangeReads,
            Capability::ConditionalReads,
            Capability::ConditionalWrites,
            Capability::PaginationTokens,
        ]
    }
    fn probe_ready(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move {
            let url = self.url(None, None, &[])?;
            self.request(http::Method::GET, url, vec![], vec![])
                .await
                .map(|_| ())
        })
    }
    fn head_bucket<'a>(&'a self, bucket: &'a BucketName) -> BackendFuture<'a, ()> {
        Box::pin(async move {
            let url = self.url(Some(bucket), None, &[])?;
            self.request(http::Method::HEAD, url, vec![], vec![])
                .await
                .map(|_| ())
                .map_err(|e| {
                    if e == BackendError::NoSuchKey {
                        BackendError::NoSuchBucket
                    } else {
                        e
                    }
                })
        })
    }
    fn list_objects_v2<'a>(&'a self, request: &'a ListRequest) -> BackendFuture<'a, ListPage> {
        Box::pin(async move {
            let mut query = vec![
                ("list-type".into(), "2".into()),
                ("prefix".into(), request.prefix.clone()),
                ("max-keys".into(), request.max_keys.to_string()),
            ];
            if let Some(value) = &request.delimiter {
                query.push(("delimiter".into(), value.clone()));
            }
            if let Some(value) = &request.continuation_token {
                query.push(("continuation-token".into(), value.clone()));
            }
            let response = self
                .request(
                    http::Method::GET,
                    self.url(Some(&request.bucket), None, &query)?,
                    vec![],
                    vec![],
                )
                .await?;
            let xml = noko_httpx::read_body(response, self.max_xml_bytes as u64)
                .await
                .map_err(|_| BackendError::Internal)?;
            let parsed =
                noko_plugin_s3_protocol::parse_list_objects_v2_xml(&xml, self.max_xml_bytes)
                    .map_err(|_| BackendError::Internal)?;
            let mut objects = Vec::with_capacity(parsed.keys.len());
            for key in parsed.keys {
                let key = ObjectKey::parse(&key)?;
                objects.push(self.head_object(&request.bucket, &key).await?);
            }
            Ok(ListPage {
                objects,
                common_prefixes: parsed.common_prefixes,
                next_token: parsed.next_continuation_token,
            })
        })
    }
    fn head_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata> {
        Box::pin(async move {
            let response = self
                .request(
                    http::Method::HEAD,
                    self.url(Some(bucket), Some(key), &[])?,
                    vec![],
                    vec![],
                )
                .await?;
            Self::metadata(key, &response)
        })
    }
    fn get_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
        range: Option<ByteRange>,
        conditions: &'a ReadConditions,
    ) -> BackendFuture<'a, GetObjectResult> {
        Box::pin(async move {
            let mut headers = Self::conditions(conditions);
            if let Some(range) = range {
                if range.start > range.end_inclusive {
                    return Err(BackendError::InvalidRange);
                }
                headers.push((
                    header::RANGE,
                    format!("bytes={}-{}", range.start, range.end_inclusive),
                ));
            }
            let response = self
                .request(
                    http::Method::GET,
                    self.url(Some(bucket), Some(key), &[])?,
                    vec![],
                    headers,
                )
                .await?;
            let mut metadata = Self::metadata(key, &response)?;
            if range.is_some() {
                if response.status() != StatusCode::PARTIAL_CONTENT {
                    return Err(BackendError::InvalidRange);
                }
                metadata.size = response
                    .headers()
                    .get(header::CONTENT_RANGE)
                    .and_then(|value| value.to_str().ok())
                    .and_then(|value| value.rsplit_once('/'))
                    .and_then(|(_, total)| total.parse().ok())
                    .ok_or(BackendError::Internal)?;
            }
            let body = noko_httpx::read_body(response, self.max_object_bytes)
                .await
                .map_err(|_| BackendError::EntityTooLarge)?;
            Ok(GetObjectResult { metadata, body })
        })
    }
    fn put_object(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata> {
        Box::pin(async move {
            if request.body.len() as u64 > self.max_object_bytes {
                return Err(BackendError::EntityTooLarge);
            }
            let path = self
                .config
                .staging_dir
                .join(format!("{}.tmp", uuid::Uuid::new_v4()));
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
                .map_err(|_| BackendError::Internal)?;
            let _guard = StagedFile(path);
            file.write_all(&request.body)
                .map_err(|_| BackendError::Internal)?;
            let conditions = ReadConditions {
                if_match: request.conditions.if_match,
                if_none_match: request.conditions.if_none_match,
            };
            let response = self
                .request(
                    http::Method::PUT,
                    self.url(Some(&request.bucket), Some(&request.key), &[])?,
                    request.body.clone(),
                    Self::conditions(&conditions),
                )
                .await?;
            let etag = response
                .headers()
                .get(header::ETAG)
                .map(|v| {
                    v.to_str()
                        .map_err(|_| BackendError::Internal)
                        .and_then(EntityTag::parse)
                })
                .transpose()?;
            Ok(ObjectMetadata {
                key: request.key,
                size: request.body.len() as u64,
                etag,
                version: None,
            })
        })
    }
    fn delete_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ()> {
        Box::pin(async move {
            self.request(
                http::Method::DELETE,
                self.url(Some(bucket), Some(key), &[])?,
                vec![],
                vec![],
            )
            .await
            .map(|_| ())
        })
    }
    fn close(&self) -> BackendFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}
