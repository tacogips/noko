#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use http::{Request, Response, StatusCode};
use noko_plugin_s3_authz::{AuthorizationPolicy, Grant};
use noko_plugin_s3_config::S3Config;
pub use noko_plugin_s3_core::PaginationKeyRing;
use noko_plugin_s3_core::{
    Backend, BackendError, ListRequest, Operation, PutObjectRequest, ReadConditions,
    WriteConditions,
};
pub use noko_plugin_s3_credfile::InboundCredentialStore;
use noko_plugin_s3_pagetoken::{PageTokenCodec, PageTokenScope};
use noko_plugin_s3_protocol::{
    ListObjectsV2, encode_error, encode_list_objects_v2, resolve_target, route_request,
};
use noko_plugin_s3_sigv4::{
    SigningRequest, sha256_hex, verify_inbound_header, verify_inbound_presigned,
};
use std::{
    io::Write,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

pub type HttpRequest = Request<Vec<u8>>;
pub type HttpResponse = Response<Vec<u8>>;

#[derive(Debug, thiserror::Error)]
#[error("invalid application configuration")]
pub struct AppError;

#[derive(Clone, Default)]
pub struct TelemetrySink(Option<Arc<Mutex<Box<dyn Write + Send>>>>);
impl TelemetrySink {
    pub fn new(writer: impl Write + Send + 'static) -> Self {
        Self(Some(Arc::new(Mutex::new(Box::new(writer)))))
    }
    fn record(&self, operation: &str, status: u16, duration: Duration, bytes: usize) {
        if let Some(writer) = &self.0
            && let Ok(mut writer) = writer.lock()
        {
            let value = serde_json::json!({"timestamp": chrono::Utc::now().to_rfc3339(), "operation": operation, "status": status, "duration_ms": duration.as_millis(), "bytes": bytes});
            let _ = writeln!(writer, "{value}");
        }
    }
}

pub struct Application {
    backend: Arc<dyn Backend>,
    config: S3Config,
    credentials: InboundCredentialStore,
    authorization: AuthorizationPolicy,
    tokens: PageTokenCodec,
    telemetry: TelemetrySink,
    ready: tokio::sync::Mutex<Option<(Instant, bool)>>,
}
impl Application {
    pub fn from_config(
        config: S3Config,
        backend: Arc<dyn Backend>,
        inbound_creds: InboundCredentialStore,
        pagination_keys: PaginationKeyRing,
        telemetry: TelemetrySink,
    ) -> Result<Self, AppError> {
        let grants = config
            .authorization
            .grants
            .iter()
            .map(|g| Grant {
                principal: g.principal.clone(),
                operation: g.operation,
                bucket: g.bucket.clone(),
                key_prefix: g.key_prefix.clone(),
            })
            .collect();
        let authorization = AuthorizationPolicy::new(grants).map_err(|_| AppError)?;
        let tokens = PageTokenCodec::new(pagination_keys).map_err(|_| AppError)?;
        Ok(Self {
            backend,
            config,
            credentials: inbound_creds,
            authorization,
            tokens,
            telemetry,
            ready: tokio::sync::Mutex::new(None),
        })
    }
    pub fn config(&self) -> &S3Config {
        &self.config
    }
    pub async fn close(&self) -> Result<(), BackendError> {
        self.backend.close().await
    }
    pub async fn handle(&self, req: HttpRequest) -> HttpResponse {
        let start = Instant::now();
        let bytes = req.body().len();
        let (operation, response) = self.process(req).await;
        self.telemetry.record(
            operation,
            response.status().as_u16(),
            start.elapsed(),
            bytes,
        );
        response
    }
    async fn process(&self, req: HttpRequest) -> (&'static str, HttpResponse) {
        if self.config.health.enabled && req.uri().path() == "/.well-known/s3-gateway/live" {
            return ("live", response(StatusCode::OK, Vec::new()));
        }
        if self.config.health.enabled && req.uri().path() == "/.well-known/s3-gateway/ready" {
            let mut ready = self.ready.lock().await;
            let value = match *ready {
                Some((at, value)) if at.elapsed() < Duration::from_millis(100) => value,
                _ => {
                    let value = self.backend.probe_ready().await.is_ok();
                    *ready = Some((Instant::now(), value));
                    value
                }
            };
            return (
                "ready",
                response(
                    if value {
                        StatusCode::OK
                    } else {
                        StatusCode::SERVICE_UNAVAILABLE
                    },
                    Vec::new(),
                ),
            );
        }
        let query: Vec<(String, String)> =
            form_urlencoded::parse(req.uri().query().unwrap_or("").as_bytes())
                .map(|(k, v)| (k.into_owned(), v.into_owned()))
                .collect();
        let get = |key: &str| {
            query
                .iter()
                .find(|(k, _)| k == key)
                .map(|(_, v)| v.as_str())
        };
        let host = req
            .headers()
            .get("host")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        let host_name = host.split(':').next().unwrap_or("").trim_end_matches('.');
        let virtual_host = self.config.virtual_host_suffixes.iter().any(|suffix| {
            host_name
                .strip_suffix(suffix.as_str())
                .and_then(|prefix| prefix.strip_suffix('.'))
                .is_some_and(|prefix| !prefix.is_empty())
        });
        let style = if virtual_host {
            noko_plugin_s3_core::AddressingStyle::VirtualHost
        } else {
            noko_plugin_s3_core::AddressingStyle::Path
        };
        if !self.config.addressing_styles.contains(&style) {
            return ("invalid", error(StatusCode::BAD_REQUEST));
        }
        let target =
            match resolve_target(host, req.uri().path(), &self.config.virtual_host_suffixes) {
                Ok(v) => v,
                Err(_) => return ("invalid", error(StatusCode::BAD_REQUEST)),
            };
        let op = match route_request(
            req.method().as_str(),
            &target,
            get("list-type") == Some("2"),
        ) {
            Ok(v) => v,
            Err(_) => return ("invalid", error(StatusCode::BAD_REQUEST)),
        };
        let label = match op {
            Operation::ListBuckets => "ListBuckets",
            Operation::HeadBucket => "HeadBucket",
            Operation::ListObjectsV2 => "ListObjectsV2",
            Operation::HeadObject => "HeadObject",
            Operation::GetObject => "GetObject",
            Operation::PutObject => "PutObject",
            Operation::DeleteObject => "DeleteObject",
        };
        let headers: Vec<(String, String)> = match req
            .headers()
            .iter()
            .map(|(k, v)| v.to_str().map(|v| (k.to_string(), v.to_owned())))
            .collect()
        {
            Ok(v) => v,
            Err(_) => return (label, error(StatusCode::FORBIDDEN)),
        };
        let signed = SigningRequest {
            method: req.method().to_string(),
            raw_path: req.uri().path().to_owned(),
            raw_query: req.uri().query().unwrap_or("").to_owned(),
            headers,
        };
        let auth = req
            .headers()
            .get("authorization")
            .and_then(|v| v.to_str().ok());
        let id = auth
            .and_then(|v| v.split("Credential=").nth(1))
            .and_then(|v| v.split('/').next())
            .or_else(|| get("X-Amz-Credential").and_then(|v| v.split('/').next()));
        let Some(credential) = id.and_then(|id| self.credentials.get(id)) else {
            return (label, error(StatusCode::FORBIDDEN));
        };
        let verified = if auth.is_some() {
            verify_inbound_header(
                &signed,
                credential,
                &self.config.accepted_sigv4_regions,
                chrono::Utc::now(),
            )
        } else {
            verify_inbound_presigned(
                &signed,
                credential,
                &self.config.accepted_sigv4_regions,
                chrono::Utc::now(),
            )
        };
        if verified.is_err() {
            return (label, error(StatusCode::FORBIDDEN));
        }
        let payload = req
            .headers()
            .get("x-amz-content-sha256")
            .and_then(|v| v.to_str().ok())
            .or_else(|| {
                query
                    .iter()
                    .find(|(name, _)| name.eq_ignore_ascii_case("x-amz-content-sha256"))
                    .map(|(_, value)| value.as_str())
            })
            .unwrap_or("UNSIGNED-PAYLOAD");
        if payload != "UNSIGNED-PAYLOAD" && payload != sha256_hex(req.body()) {
            return (label, error(StatusCode::FORBIDDEN));
        }
        let Some(bucket) = target.bucket.as_ref() else {
            return (label, error(StatusCode::FORBIDDEN));
        };
        let principal = credential.principal_id.as_str();
        let key = if op == Operation::ListObjectsV2 {
            Some(get("prefix").unwrap_or(""))
        } else {
            target.key.as_ref().map(|k| k.as_str())
        };
        if !self
            .authorization
            .authorize(principal, op, bucket.as_str(), key)
        {
            return (label, error(StatusCode::FORBIDDEN));
        }
        let conditions = ReadConditions {
            if_match: req
                .headers()
                .get("if-match")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| noko_plugin_s3_core::EntityTag::parse(s).ok()),
            if_none_match: req
                .headers()
                .get("if-none-match")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| noko_plugin_s3_core::EntityTag::parse(s).ok()),
        };
        if matches!(
            op,
            Operation::HeadObject
                | Operation::GetObject
                | Operation::PutObject
                | Operation::DeleteObject
        ) && target.key.is_none()
        {
            return (label, error(StatusCode::BAD_REQUEST));
        }
        let result = match op {
            Operation::HeadBucket => self
                .backend
                .head_bucket(bucket)
                .await
                .map(|()| response(StatusCode::OK, Vec::new())),
            Operation::HeadObject => self
                .backend
                .head_object(
                    bucket,
                    match target.key.as_ref() {
                        Some(key) => key,
                        None => return (label, error(StatusCode::BAD_REQUEST)),
                    },
                )
                .await
                .and_then(|metadata| {
                    let matches = |wanted: &noko_plugin_s3_core::EntityTag| {
                        wanted.as_str() == "*" || metadata.etag.as_ref() == Some(wanted)
                    };
                    if conditions.if_match.as_ref().is_some_and(|v| !matches(v)) {
                        return Err(BackendError::PreconditionFailed);
                    }
                    if conditions.if_none_match.as_ref().is_some_and(matches) {
                        return Err(BackendError::NotModified);
                    }
                    Ok(object_response(StatusCode::OK, Vec::new(), &metadata))
                }),
            Operation::GetObject => {
                let object_key = match target.key.as_ref() {
                    Some(key) => key,
                    None => return (label, error(StatusCode::BAD_REQUEST)),
                };
                let range = if let Some(value) = req.headers().get("range") {
                    let Some((start, end)) = value
                        .to_str()
                        .ok()
                        .and_then(|v| v.strip_prefix("bytes="))
                        .and_then(|v| v.split_once('-'))
                    else {
                        return (label, error(StatusCode::RANGE_NOT_SATISFIABLE));
                    };
                    let size = match self.backend.head_object(bucket, object_key).await {
                        Ok(metadata) => metadata.size,
                        Err(e) => return (label, map_error(e)),
                    };
                    if size == 0 {
                        return (label, error(StatusCode::RANGE_NOT_SATISFIABLE));
                    }
                    let bounds = if start.is_empty() {
                        end.parse::<u64>()
                            .ok()
                            .filter(|&n| n > 0)
                            .map(|n| (size.saturating_sub(n), size - 1))
                    } else {
                        start.parse::<u64>().ok().and_then(|first| {
                            let last = if end.is_empty() {
                                Some(size - 1)
                            } else {
                                end.parse::<u64>().ok().map(|n| n.min(size - 1))
                            }?;
                            (first < size && first <= last).then_some((first, last))
                        })
                    };
                    let Some((start, end_inclusive)) = bounds else {
                        return (label, error(StatusCode::RANGE_NOT_SATISFIABLE));
                    };
                    Some(noko_plugin_s3_core::ByteRange {
                        start,
                        end_inclusive,
                    })
                } else {
                    None
                };
                self.backend
                    .get_object(bucket, object_key, range, &conditions)
                    .await
                    .and_then(|v| {
                        if v.body.len() as u64 > self.config.limits.max_object_bytes {
                            return Err(BackendError::EntityTooLarge);
                        }
                        let mut result = object_response(
                            if range.is_some() {
                                StatusCode::PARTIAL_CONTENT
                            } else {
                                StatusCode::OK
                            },
                            v.body,
                            &v.metadata,
                        );
                        if let Some(range) = range {
                            if let Ok(value) = http::HeaderValue::from_str(&format!(
                                "bytes {}-{}/{}",
                                range.start, range.end_inclusive, v.metadata.size
                            )) {
                                result
                                    .headers_mut()
                                    .insert(http::header::CONTENT_RANGE, value);
                            }
                            if let Ok(value) =
                                http::HeaderValue::from_str(&result.body().len().to_string())
                            {
                                result
                                    .headers_mut()
                                    .insert(http::header::CONTENT_LENGTH, value);
                            }
                        }
                        Ok(result)
                    })
            }
            Operation::PutObject => self
                .backend
                .put_object(PutObjectRequest {
                    bucket: bucket.clone(),
                    key: match target.key.clone() {
                        Some(key) => key,
                        None => return (label, error(StatusCode::BAD_REQUEST)),
                    },
                    body: req.body().clone(),
                    conditions: WriteConditions {
                        if_match: conditions.if_match,
                        if_none_match: conditions.if_none_match,
                    },
                })
                .await
                .map(|_| response(StatusCode::OK, Vec::new())),
            Operation::DeleteObject => self
                .backend
                .delete_object(
                    bucket,
                    match target.key.as_ref() {
                        Some(key) => key,
                        None => return (label, error(StatusCode::BAD_REQUEST)),
                    },
                )
                .await
                .map(|()| response(StatusCode::NO_CONTENT, Vec::new())),
            Operation::ListObjectsV2 => {
                let scope = PageTokenScope {
                    backend: format!("{:?}", self.backend.kind()),
                    principal: principal.to_owned(),
                    operation: label.to_owned(),
                    bucket: bucket.to_string(),
                    grant_prefix: self
                        .config
                        .authorization
                        .grants
                        .iter()
                        .find(|grant| {
                            grant.principal == principal
                                && grant.operation == op
                                && grant.bucket == bucket.as_str()
                                && grant.key_prefix.as_ref().is_none_or(|prefix| {
                                    get("prefix").unwrap_or("").starts_with(prefix)
                                })
                        })
                        .and_then(|grant| grant.key_prefix.clone())
                        .unwrap_or_default(),
                    requested_prefix: get("prefix").unwrap_or("").to_owned(),
                    delimiter: get("delimiter").unwrap_or("").to_owned(),
                };
                let now = chrono::Utc::now().timestamp().max(0) as u64;
                let cursor = match get("continuation-token") {
                    Some(token) => match self.tokens.decode(token, &scope, now) {
                        Ok(v) => Some(v),
                        Err(_) => return (label, error(StatusCode::BAD_REQUEST)),
                    },
                    None => None,
                };
                let request = ListRequest {
                    bucket: bucket.clone(),
                    prefix: scope.requested_prefix.clone(),
                    delimiter: get("delimiter").map(str::to_owned),
                    continuation_token: cursor,
                    max_keys: get("max-keys")
                        .and_then(|v| v.parse::<usize>().ok())
                        .unwrap_or(1000)
                        .min(1000),
                };
                match self.backend.list_objects_v2(&request).await {
                    Ok(page) => {
                        let token = match page.next_token {
                            Some(cursor) => match self.tokens.encode(&scope, &cursor, now) {
                                Ok(v) => Some(v),
                                Err(_) => return (label, error(StatusCode::INTERNAL_SERVER_ERROR)),
                            },
                            None => None,
                        };
                        Ok(response(
                            StatusCode::OK,
                            encode_list_objects_v2(&ListObjectsV2 {
                                keys: page.objects.iter().map(|v| v.key.to_string()).collect(),
                                common_prefixes: page.common_prefixes,
                                is_truncated: token.is_some(),
                                next_continuation_token: token,
                            })
                            .into_bytes(),
                        ))
                    }
                    Err(e) => Err(e),
                }
            }
            Operation::ListBuckets => Err(BackendError::AccessDenied),
        };
        (label, result.unwrap_or_else(map_error))
    }
}
fn response(status: StatusCode, body: Vec<u8>) -> HttpResponse {
    let mut r = Response::new(body);
    *r.status_mut() = status;
    r
}
fn error(status: StatusCode) -> HttpResponse {
    response(
        status,
        encode_error(
            status.canonical_reason().unwrap_or("Error"),
            status.canonical_reason().unwrap_or("Error"),
        )
        .into_bytes(),
    )
}
fn map_error(e: BackendError) -> HttpResponse {
    error(match e {
        BackendError::NoSuchBucket | BackendError::NoSuchKey => StatusCode::NOT_FOUND,
        BackendError::AccessDenied => StatusCode::FORBIDDEN,
        BackendError::PreconditionFailed => StatusCode::PRECONDITION_FAILED,
        BackendError::NotModified => StatusCode::NOT_MODIFIED,
        BackendError::InvalidRange => StatusCode::RANGE_NOT_SATISFIABLE,
        BackendError::EntityTooLarge => StatusCode::PAYLOAD_TOO_LARGE,
        BackendError::RecoveryLimitExceeded => StatusCode::INTERNAL_SERVER_ERROR,
        BackendError::Unavailable => StatusCode::SERVICE_UNAVAILABLE,
        BackendError::Unsupported => StatusCode::NOT_IMPLEMENTED,
        BackendError::Internal => StatusCode::INTERNAL_SERVER_ERROR,
        _ => StatusCode::BAD_REQUEST,
    })
}

fn object_response(
    status: StatusCode,
    body: Vec<u8>,
    metadata: &noko_plugin_s3_core::ObjectMetadata,
) -> HttpResponse {
    let mut result = response(status, body);
    if let Ok(value) = http::HeaderValue::from_str(&metadata.size.to_string()) {
        result
            .headers_mut()
            .insert(http::header::CONTENT_LENGTH, value);
    }
    if let Some(etag) = &metadata.etag
        && let Ok(value) = http::HeaderValue::from_str(etag.as_str())
    {
        result.headers_mut().insert(http::header::ETAG, value);
    }
    if let Some(version) = &metadata.version
        && let Ok(value) = http::HeaderValue::from_str(version.as_str())
    {
        result.headers_mut().insert("x-amz-version-id", value);
    }
    result
}
