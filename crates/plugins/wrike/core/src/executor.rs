//! Synchronous capability executor backed by the bounded HTTP transport.
use crate::transport::{Transport, TransportResponse};
use crate::{Executor, RetryDecision, Secret, Tier, retry_decision};
use bytes::Bytes;
use http::{
    Method, Request,
    header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE},
};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Debug, thiserror::Error)]
pub enum ExecutorError {
    #[error("invalid capability arguments")]
    InvalidArguments,
    #[error("capability is unsupported")]
    Unsupported,
    #[error("authentication failed")]
    Authentication,
    #[error("request rejected (HTTP {0})")]
    Rejected(u16),
    #[error("service unavailable (HTTP {0})")]
    Unavailable(u16),
    #[error("request outcome unknown")]
    OutcomeUnknown,
    #[error("HTTP transport failed")]
    Transport,
    #[error("invalid service response")]
    InvalidResponse,
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}

pub struct HttpExecutor {
    base: url::Url,
    token: Mutex<Secret>,
    tier: Tier,
    refresher: Option<Arc<dyn TokenRefresher>>,
    transport: Transport,
    output: Option<noko_fsafe::Root>,
    input: Option<noko_fsafe::Root>,
    #[cfg(debug_assertions)]
    test_origin: Option<url::Url>,
}

/// Supplies a fresh access token after an authentication failure.
pub trait TokenRefresher: Send + Sync {
    fn refresh(&self) -> Result<Secret, ExecutorError>;
}
impl<F> TokenRefresher for F
where
    F: Fn() -> Result<Secret, ExecutorError> + Send + Sync,
{
    fn refresh(&self) -> Result<Secret, ExecutorError> {
        self()
    }
}
impl HttpExecutor {
    pub fn new(base: url::Url, token: Secret, tier: Tier) -> Result<Self, ExecutorError> {
        if !crate::auth::valid_base_url(&base)
            || token.expose().is_empty()
            || !token.expose().bytes().all(|b| b.is_ascii_graphic())
        {
            return Err(ExecutorError::InvalidArguments);
        }
        Ok(Self {
            base,
            token: Mutex::new(token),
            tier,
            refresher: None,
            transport: Transport::new(),
            output: None,
            input: None,
            #[cfg(debug_assertions)]
            test_origin: None,
        })
    }
    /// Routes requests to a loopback mock in debug test builds only.
    #[cfg(debug_assertions)]
    #[doc(hidden)]
    pub fn new_for_test(
        origin: url::Url,
        token: Secret,
        tier: Tier,
    ) -> Result<Self, ExecutorError> {
        if origin.scheme() != "http"
            || origin.host_str() != Some("127.0.0.1")
            || origin.port().is_none()
            || origin.path() != "/"
            || origin.query().is_some()
            || origin.fragment().is_some()
            || !origin.username().is_empty()
            || origin.password().is_some()
        {
            return Err(ExecutorError::InvalidArguments);
        }
        let mut executor = Self::new(
            url::Url::parse("https://www.wrike.com/api/v4")
                .map_err(|_| ExecutorError::InvalidArguments)?,
            token,
            tier,
        )?;
        executor.test_origin = Some(origin);
        Ok(executor)
    }
    /// Configure a pinned, symlink-free directory for attachment output.
    pub fn with_output_directory(mut self, path: &std::path::Path) -> Result<Self, ExecutorError> {
        self.output = Some(
            noko_fsafe::Root::open(path, true, None)
                .map_err(|_| ExecutorError::InvalidArguments)?,
        );
        Ok(self)
    }
    /// Configure a pinned, symlink-free directory for attachment input.
    pub fn with_input_directory(mut self, path: &std::path::Path) -> Result<Self, ExecutorError> {
        self.input = Some(
            noko_fsafe::Root::open(path, true, None)
                .map_err(|_| ExecutorError::InvalidArguments)?,
        );
        Ok(self)
    }
    /// Configures the hook used for a single refresh on HTTP 401.
    pub fn with_refresher(mut self, refresher: impl TokenRefresher + 'static) -> Self {
        self.refresher = Some(Arc::new(refresher));
        self
    }
    async fn execute_async(&self, capability: &str, args: Value) -> Result<Value, ExecutorError> {
        let mut request = {
            let token = self
                .token
                .lock()
                .map_err(|_| ExecutorError::Authentication)?;
            build_request(&self.base, &token, self.tier, capability, &args)?
        };
        if capability == "attachments.update" {
            return Err(ExecutorError::Unsupported);
        }
        if matches!(
            capability,
            "attachments.upload.task" | "attachments.upload.folder"
        ) {
            let file = args
                .get("input")
                .and_then(|v| v.get("filePath"))
                .and_then(Value::as_str)
                .ok_or(ExecutorError::InvalidArguments)?;
            let path = std::path::Path::new(file);
            if path.components().count() != 1
                || !matches!(
                    path.components().next(),
                    Some(std::path::Component::Normal(_))
                )
                || !file
                    .bytes()
                    .all(|b| b.is_ascii_graphic() && b != b'/' && b != b'\\')
            {
                return Err(ExecutorError::InvalidArguments);
            }
            let input = self.input.as_ref().ok_or(ExecutorError::Unsupported)?;
            let bytes = input
                .read_file(file, 16 * 1024 * 1024)
                .map_err(|_| ExecutorError::InvalidArguments)?;
            request.headers_mut().insert(
                "x-file-name",
                http::HeaderValue::from_str(file).map_err(|_| ExecutorError::InvalidArguments)?,
            );
            request.headers_mut().insert(
                CONTENT_TYPE,
                http::HeaderValue::from_static("application/octet-stream"),
            );
            *request.body_mut() = Bytes::from(bytes);
        }
        let transport = &self.transport;
        let cancel = CancellationToken::new();
        run_request(
            &request,
            if matches!(capability, "attachments.download" | "attachments.preview") {
                let destination = args
                    .get("destination")
                    .and_then(Value::as_str)
                    .ok_or(ExecutorError::InvalidArguments)?;
                let path = std::path::Path::new(destination);
                if path.components().count() != 1
                    || !matches!(
                        path.components().next(),
                        Some(std::path::Component::Normal(_))
                    )
                {
                    return Err(ExecutorError::InvalidArguments);
                }
                Some((
                    self.output.as_ref().ok_or(ExecutorError::Unsupported)?,
                    destination,
                ))
            } else {
                None
            },
            |request| {
                transport.send_with_route(request, &cancel, true, |request| {
                    #[cfg(debug_assertions)]
                    let mut request = request;
                    #[cfg(debug_assertions)]
                    if let Some(origin) = &self.test_origin {
                        let suffix = request
                            .uri()
                            .path_and_query()
                            .ok_or(crate::transport::TransportError::InvalidRequest)?
                            .as_str();
                        *request.uri_mut() =
                            format!("{}{suffix}", origin.as_str().trim_end_matches('/'))
                                .parse()
                                .map_err(|_| crate::transport::TransportError::InvalidRequest)?;
                    }
                    Ok(request)
                })
            },
            || {
                let token = self
                    .refresher
                    .as_ref()
                    .ok_or(ExecutorError::Authentication)?
                    .refresh()?;
                let header = authorization(&token)?;
                *self
                    .token
                    .lock()
                    .map_err(|_| ExecutorError::Authentication)? = token;
                Ok(header)
            },
        )
        .await
    }
}
impl Executor for HttpExecutor {
    type Error = ExecutorError;
    fn is_redaction_failure(error: &Self::Error) -> bool {
        matches!(error, ExecutorError::Redaction(_))
    }
    fn execute(&self, capability_id: &str, args: Value) -> Result<Value, Self::Error> {
        // A dedicated thread permits callers already inside a Tokio runtime to use this synchronous trait.
        std::thread::scope(|scope| {
            scope
                .spawn(|| {
                    static RUNTIME: OnceLock<Result<tokio::runtime::Runtime, ()>> = OnceLock::new();
                    let runtime = RUNTIME
                        .get_or_init(|| {
                            tokio::runtime::Builder::new_current_thread()
                                .enable_all()
                                .build()
                                .map_err(|_| ())
                        })
                        .as_ref()
                        .map_err(|_| ExecutorError::Transport)?;
                    runtime.block_on(self.execute_async(capability_id, args))
                })
                .join()
                .map_err(|_| ExecutorError::Transport)?
        })
    }
}

fn response_redactor(
    original: &Request<Bytes>,
    outgoing: &Request<Bytes>,
) -> noko_redact::Redactor {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for request in [original, outgoing] {
        if let Some(token) = request
            .headers()
            .get(AUTHORIZATION)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.strip_prefix("Bearer "))
        {
            redactor.register_exact_secret(token);
        }
    }
    redactor
}

fn scrub_response_value(
    redactor: &noko_redact::Redactor,
    value: &Value,
) -> Result<Value, ExecutorError> {
    let input = serde_json::to_string(value).map_err(|_| ExecutorError::InvalidResponse)?;
    let clean = redactor.scrub_json_response(&input)?;
    serde_json::from_str(&clean).map_err(|_| ExecutorError::InvalidResponse)
}

fn ensure_safe_download(
    redactor: &noko_redact::Redactor,
    bytes: &[u8],
) -> Result<(), ExecutorError> {
    if redactor.redact_bytes(bytes) != bytes {
        return Err(noko_redact::RedactionFailure.into());
    }
    // Credentials are ASCII; lossy decoding preserves their raw and encoded
    // spellings while permitting unrelated binary attachment bytes.
    let text = String::from_utf8_lossy(bytes);
    if redactor.scrub_response(&text)? != text {
        return Err(noko_redact::RedactionFailure.into());
    }
    if serde_json::from_str::<Value>(&text).is_ok() && redactor.scrub_json_response(&text)? != text
    {
        return Err(noko_redact::RedactionFailure.into());
    }
    Ok(())
}

async fn run_request<F, Fut, R>(
    request: &Request<Bytes>,
    output: Option<(&noko_fsafe::Root, &str)>,
    mut send: F,
    mut refresh: R,
) -> Result<Value, ExecutorError>
where
    F: FnMut(Request<Bytes>) -> Fut,
    Fut: std::future::Future<Output = Result<TransportResponse, crate::transport::TransportError>>,
    R: FnMut() -> Result<http::HeaderValue, ExecutorError>,
{
    let get = request.method() == Method::GET;
    let result = tokio::time::timeout(Duration::from_secs(30), async {
        let mut attempt = 0;
        let mut did_refresh = false;
        let mut outgoing = request.clone();
        loop {
            let response = send(outgoing.clone()).await;
            let status = response.as_ref().ok().map(|r| r.status.as_u16());
            if let Ok(ref r) = response
                && r.status.is_success()
            {
                let redactor = response_redactor(request, &outgoing);
                if let Some((root, destination)) = output {
                    ensure_safe_download(&redactor, &r.body)?;
                    let metadata = json!({"data": {"path": destination, "byteCount": r.body.len(), "contentType": r.headers.get(CONTENT_TYPE).and_then(|v| v.to_str().ok())}});
                    let metadata = scrub_response_value(&redactor, &metadata)?;
                    root.write_atomic(destination, &r.body, 0o600).map_err(|_| ExecutorError::InvalidArguments)?;
                    return Ok(metadata);
                }
                let mut body: Value = if r.body.is_empty() {
                    Value::Null
                } else {
                    serde_json::from_slice(&r.body).map_err(|_| ExecutorError::InvalidResponse)?
                };
                if let Some(value) = r
                    .headers
                    .get("x-next-page-token")
                    .and_then(|v| v.to_str().ok())
                    && let Some(map) = body.as_object_mut()
                {
                    map.insert("nextPageToken".into(), json!(value));
                }
                return scrub_response_value(&redactor, &body);
            }
            if get
                && matches!(
                    response,
                    Err(crate::transport::TransportError::Http(
                        noko_httpx::HttpxError::BodyTooLarge { .. }
                    ))
                )
            {
                return Err(ExecutorError::InvalidResponse);
            }
            if matches!(
                response,
                Err(crate::transport::TransportError::InvalidRequest
                    | crate::transport::TransportError::RedirectRefused)
            ) {
                return Err(ExecutorError::Transport);
            }
            match retry_decision(get, did_refresh, status, attempt, 3) {
                RetryDecision::RefreshOnce => {
                    did_refresh = true;
                    outgoing.headers_mut().insert(AUTHORIZATION, refresh()?);
                }
                RetryDecision::Retry => {
                    let base_ms = 500_u64 * (1 << attempt);
                    // Stable alternating offsets bound the delay to 20% jitter.
                    let jittered_ms = if attempt % 2 == 0 {
                        base_ms * 80 / 100
                    } else {
                        base_ms * 120 / 100
                    };
                    tokio::time::sleep(Duration::from_millis(jittered_ms.min(8_000))).await;
                    attempt += 1;
                }
                RetryDecision::OutcomeUnknown => return Err(ExecutorError::OutcomeUnknown),
                _ => {
                    return Err(match status {
                        Some(401 | 403) => ExecutorError::Authentication,
                        Some(code @ 400..=499) => ExecutorError::Rejected(code),
                        Some(code) => ExecutorError::Unavailable(code),
                        None => ExecutorError::Transport,
                    });
                }
            }
        }
    })
    .await;
    result.unwrap_or({
        if get {
            Err(ExecutorError::Transport)
        } else {
            Err(ExecutorError::OutcomeUnknown)
        }
    })
}

fn definition(id: &str, max_tier: Tier) -> Result<Value, ExecutorError> {
    static DEFINITIONS: OnceLock<Result<Vec<(Tier, Value)>, ()>> = OnceLock::new();
    let definitions = DEFINITIONS
        .get_or_init(|| {
            let mut all = Vec::new();
            for (tier, source) in [
                (
                    Tier::Reader,
                    include_str!("../../read/src/definitions.json"),
                ),
                (
                    Tier::Writer,
                    include_str!("../../write/src/definitions.json"),
                ),
                (
                    Tier::Admin,
                    include_str!("../../admin/src/definitions.json"),
                ),
            ] {
                let parsed: Vec<Value> = serde_json::from_str(source).map_err(|_| ())?;
                all.extend(parsed.into_iter().map(|value| (tier, value)));
            }
            Ok(all)
        })
        .as_ref()
        .map_err(|_| ExecutorError::Unsupported)?;
    definitions
        .iter()
        .find(|(tier, value)| *tier <= max_tier && value["id"] == id)
        .map(|(_, value)| value.clone())
        .ok_or(ExecutorError::Unsupported)
}
fn scalar(v: &Value) -> Result<String, ExecutorError> {
    match v {
        Value::String(s) => Ok(s.clone()),
        Value::Bool(_) | Value::Number(_) => Ok(v.to_string()),
        Value::Array(_) | Value::Object(_) => {
            let mut value = v.clone();
            value.sort_all_objects();
            serde_json::to_string(&value).map_err(|_| ExecutorError::InvalidArguments)
        }
        _ => Err(ExecutorError::InvalidArguments),
    }
}
fn path_value(v: &Value) -> Result<String, ExecutorError> {
    let s = if let Some(a) = v.as_array() {
        a.iter()
            .map(scalar)
            .collect::<Result<Vec<_>, _>>()?
            .join(",")
    } else {
        scalar(v)?
    };
    if s.is_empty() || s == "." || s == ".." {
        return Err(ExecutorError::InvalidArguments);
    }
    Ok(url::form_urlencoded::byte_serialize(s.as_bytes())
        .collect::<String>()
        .replace('+', "%20"))
}
fn bind(
    fields: &[Value],
    values: &Value,
    path: &mut String,
    query: &mut Vec<(String, String)>,
    form: &mut Vec<(String, String)>,
) -> Result<(), ExecutorError> {
    let obj = values.as_object().ok_or(ExecutorError::InvalidArguments)?;
    if obj.keys().any(|k| !fields.iter().any(|f| f["name"] == *k)) {
        return Err(ExecutorError::InvalidArguments);
    }
    for field in fields {
        let name = field["name"]
            .as_str()
            .ok_or(ExecutorError::InvalidArguments)?;
        let Some(value) = obj.get(name).filter(|v| !v.is_null()) else {
            if field["required"] == true {
                return Err(ExecutorError::InvalidArguments);
            }
            continue;
        };
        let binding = &field["binding"];
        let target = binding["name"].as_str().unwrap_or(name);
        match binding["kind"].as_str().unwrap_or("") {
            "path" => *path = path.replace(&format!("{{{target}}}"), &path_value(value)?),
            "query" | "queryJSON" | "queryList" => query.push((target.into(), scalar(value)?)),
            "bodyForm" | "bodyJSON" if target.starts_with("project.") => {
                let mut value = value.clone();
                value.sort_all_objects();
                form.push((target.into(), value.to_string()));
            }
            "bodyForm" | "bodyJSON" => form.push((target.into(), scalar(value)?)),
            "container" => bind(
                field["type"]["shape"]["fields"]
                    .as_array()
                    .ok_or(ExecutorError::InvalidArguments)?,
                value,
                path,
                query,
                form,
            )?,
            "page" => {
                for (k, v) in value.as_object().ok_or(ExecutorError::InvalidArguments)? {
                    if !v.is_null() {
                        if !["pageSize", "nextPageToken"].contains(&k.as_str()) {
                            return Err(ExecutorError::InvalidArguments);
                        }
                        query.push((k.clone(), scalar(v)?));
                    }
                }
            }
            "scope" | "destinationPath" | "filePath" => (),
            _ => return Err(ExecutorError::Unsupported),
        }
    }
    Ok(())
}
pub(crate) fn build_request(
    base: &url::Url,
    token: &Secret,
    tier: Tier,
    id: &str,
    args: &Value,
) -> Result<Request<Bytes>, ExecutorError> {
    let def = definition(id, tier)?;
    let mut path = def["pathTemplate"]
        .as_str()
        .ok_or(ExecutorError::InvalidArguments)?
        .to_string();
    if let Some(scope) = args.get("scope").filter(|v| !v.is_null()) {
        let object = scope.as_object().ok_or(ExecutorError::InvalidArguments)?;
        if object.len() != 1 {
            return Err(ExecutorError::InvalidArguments);
        }
        let (relation, value) = object
            .iter()
            .next()
            .ok_or(ExecutorError::InvalidArguments)?;
        let variant = def["scopeVariants"]
            .as_array()
            .and_then(|a| a.iter().find(|v| v["relation"] == *relation))
            .ok_or(ExecutorError::InvalidArguments)?;
        path = variant["pathTemplate"]
            .as_str()
            .ok_or(ExecutorError::InvalidArguments)?
            .replace("{scopeId}", &path_value(value)?);
    }
    let mut query = Vec::new();
    let mut form = Vec::new();
    bind(
        def["arguments"]
            .as_array()
            .ok_or(ExecutorError::InvalidArguments)?,
        args,
        &mut path,
        &mut query,
        &mut form,
    )?;
    if matches!(id, "projects.create" | "projects.update") {
        let mut project = serde_json::Map::new();
        let mut ordinary = Vec::new();
        for (key, value) in form {
            if let Some(field) = key.strip_prefix("project.") {
                let value =
                    serde_json::from_str(&value).map_err(|_| ExecutorError::InvalidArguments)?;
                project.insert(field.to_owned(), value);
            } else {
                ordinary.push((key, value));
            }
        }
        form = ordinary;
        if id == "projects.create" || !project.is_empty() {
            let mut value = Value::Object(project);
            value.sort_all_objects();
            form.push(("project".into(), value.to_string()));
        }
    }
    if path.is_empty() || path.contains('{') || path.contains('}') {
        return Err(ExecutorError::InvalidArguments);
    }
    let mut url = base.clone();
    url.set_path(&format!("{}{}", base.path().trim_end_matches('/'), path));
    if !query.is_empty() {
        url.query_pairs_mut().extend_pairs(query);
    }
    let method: Method = def["method"]
        .as_str()
        .ok_or(ExecutorError::InvalidArguments)?
        .parse()
        .map_err(|_| ExecutorError::InvalidArguments)?;
    let encoded = url::form_urlencoded::Serializer::new(String::new())
        .extend_pairs(form)
        .finish();
    let authorization = authorization(token)?;
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(ACCEPT, "application/json")
        .header(AUTHORIZATION, authorization)
        .header(CONTENT_TYPE, "application/x-www-form-urlencoded")
        .body(Bytes::from(encoded))
        .map_err(|_| ExecutorError::InvalidArguments)
}

fn authorization(token: &Secret) -> Result<http::HeaderValue, ExecutorError> {
    if token.expose().is_empty() || !token.expose().bytes().all(|b| b.is_ascii_graphic()) {
        return Err(ExecutorError::Authentication);
    }
    let mut header = http::HeaderValue::from_str(&format!("Bearer {}", token.expose()))
        .map_err(|_| ExecutorError::Authentication)?;
    header.set_sensitive(true);
    Ok(header)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::TransportError;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path},
    };

    fn request(id: &str, args: Value) -> Request<Bytes> {
        build_request(
            &url::Url::parse("https://www.wrike.com/api/v4").unwrap(),
            &Secret::new("synthetic-secret".into()),
            if id == "tasks.create" {
                Tier::Writer
            } else {
                Tier::Admin
            },
            id,
            &args,
        )
        .unwrap()
    }
    async fn send_mock(req: &Request<Bytes>, server: &MockServer) -> Result<Value, ExecutorError> {
        let transport = Transport::new();
        let cancel = CancellationToken::new();
        run_request(
            req,
            None,
            |outgoing| {
                transport.send_with_route(outgoing, &cancel, true, |mut routed| {
                    let suffix = routed.uri().path_and_query().unwrap().as_str();
                    *routed.uri_mut() = format!("{}{suffix}", server.uri())
                        .parse()
                        .map_err(|_| TransportError::InvalidRequest)?;
                    Ok(routed)
                })
            },
            || Err(ExecutorError::Authentication),
        )
        .await
    }
    #[tokio::test]
    async fn success_and_pagination_header() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/api/v4/tasks"))
            .respond_with(
                ResponseTemplate::new(200)
                    .insert_header("x-next-page-token", "cursor1")
                    .set_body_json(json!({"data": []})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let result = send_mock(
            &request("tasks.list", json!({"page":{"pageSize":10}})),
            &server,
        )
        .await
        .unwrap();
        assert_eq!(result["nextPageToken"], "cursor1");
    }
    #[tokio::test]
    async fn empty_successful_response_returns_null() {
        let server = MockServer::start().await;
        Mock::given(method("DELETE"))
            .respond_with(ResponseTemplate::new(204))
            .expect(1)
            .mount(&server)
            .await;
        let request = Request::builder()
            .method(Method::DELETE)
            .uri("https://www.wrike.com/api/v4/tasks/synthetic")
            .body(Bytes::new())
            .unwrap();
        assert_eq!(send_mock(&request, &server).await.unwrap(), Value::Null);
    }
    #[tokio::test]
    async fn status_retry_bounds_and_secret_redaction() {
        for (code, expected, count) in [
            (400, "request rejected (HTTP 400)", 1),
            (401, "authentication failed", 1),
            (503, "service unavailable (HTTP 503)", 3),
        ] {
            let server = MockServer::start().await;
            Mock::given(method("GET"))
                .respond_with(ResponseTemplate::new(code).set_body_string("synthetic-secret"))
                .expect(count)
                .mount(&server)
                .await;
            let error = send_mock(&request("contacts.list", json!({})), &server)
                .await
                .unwrap_err();
            assert_eq!(error.to_string(), expected);
            assert!(!format!("{error:?} {error}").contains("synthetic-secret"));
        }
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(503))
            .expect(1)
            .mount(&server)
            .await;
        let err = send_mock(
            &request(
                "tasks.create",
                json!({"input":{"folderId":"ABC","title":"fixture"}}),
            ),
            &server,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, ExecutorError::OutcomeUnknown));
    }
    #[tokio::test]
    async fn configured_loopback_origin_dispatches_real_request() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(header("authorization", "Bearer synthetic-secret"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data": []})))
            .expect(1)
            .mount(&server)
            .await;
        let base = url::Url::parse(&format!("{}/api/v4", server.uri())).unwrap();
        let executor =
            HttpExecutor::new(base, Secret::new("synthetic-secret".into()), Tier::Reader).unwrap();
        assert!(
            executor
                .execute_async("contacts.list", json!({}))
                .await
                .is_ok()
        );
    }
    #[tokio::test]
    async fn refreshes_once_and_rebuilds_authorization() {
        for final_status in [200, 401] {
            let server = MockServer::start().await;
            Mock::given(header("authorization", "Bearer synthetic-secret"))
                .respond_with(ResponseTemplate::new(401))
                .expect(1)
                .mount(&server)
                .await;
            Mock::given(header("authorization", "Bearer refreshed-token"))
                .respond_with(
                    ResponseTemplate::new(final_status).set_body_json(json!({"data": []})),
                )
                .expect(1)
                .mount(&server)
                .await;
            let transport = Transport::new();
            let cancel = CancellationToken::new();
            let count = std::cell::Cell::new(0);
            let result = run_request(
                &request("contacts.list", json!({})),
                None,
                |outgoing| {
                    transport.send_with_route(outgoing, &cancel, true, |mut routed| {
                        let suffix = routed.uri().path_and_query().unwrap().as_str();
                        *routed.uri_mut() = format!("{}{suffix}", server.uri())
                            .parse()
                            .map_err(|_| TransportError::InvalidRequest)?;
                        Ok(routed)
                    })
                },
                || {
                    count.set(count.get() + 1);
                    authorization(&Secret::new("refreshed-token".into()))
                },
            )
            .await;
            assert_eq!(count.get(), 1);
            if final_status == 200 {
                assert!(result.is_ok());
            } else {
                assert!(matches!(result, Err(ExecutorError::Authentication)));
            }
        }
    }

    #[test]
    fn reader_cannot_invoke_higher_tier_capabilities() {
        let executor = HttpExecutor::new(
            url::Url::parse("https://www.wrike.com/api/v4").unwrap(),
            Secret::new("token".into()),
            Tier::Reader,
        )
        .unwrap();
        for id in ["tasks.create", "groups.delete"] {
            assert!(matches!(
                executor.execute(id, json!({})),
                Err(ExecutorError::Unsupported)
            ));
        }
    }

    #[test]
    fn path_segments_and_form_values_are_encoded() {
        let get = request("tasks.get", json!({"id":"a/b ?"}));
        assert_eq!(get.uri().path(), "/api/v4/tasks/a%2Fb%20%3F");
        let write = request(
            "tasks.create",
            json!({"input":{"folderId":"folder", "title":"a&b"}}),
        );
        assert_eq!(write.body(), &Bytes::from_static(b"title=a%26b"));
    }
    #[cfg(unix)]
    #[tokio::test(flavor = "multi_thread")]
    async fn attachment_paths_and_size_are_contained() {
        use std::os::unix::fs::symlink;
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let target = outside.path().join("outside");
        std::fs::write(&target, b"unchanged").unwrap();
        symlink(&target, root.join("link")).unwrap();
        std::fs::write(root.join("large"), vec![0; 16 * 1024 * 1024 + 1]).unwrap();
        let server = MockServer::start().await;
        let executor = HttpExecutor::new_for_test(
            url::Url::parse(&server.uri()).unwrap(),
            Secret::new("token".into()),
            Tier::Writer,
        )
        .unwrap()
        .with_input_directory(&root)
        .unwrap()
        .with_output_directory(&root)
        .unwrap();
        for file in ["link", "large", "../outside"] {
            assert!(
                executor
                    .execute(
                        "attachments.upload.task",
                        json!({"input":{"taskId":"id","filePath":file}})
                    )
                    .is_err()
            );
        }
        Mock::given(method("GET"))
            .and(path("/api/v4/attachments/id/download"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(vec![1; 16 * 1024 * 1024 + 1]))
            .expect(1)
            .mount(&server)
            .await;
        assert!(matches!(
            executor.execute(
                "attachments.download",
                json!({"id":"id","destination":"large-output"})
            ),
            Err(ExecutorError::InvalidResponse)
        ));
        assert!(!root.join("large-output").exists());
        Mock::given(method("GET"))
            .and(path("/api/v4/attachments/other/download"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(b"replacement".to_vec()))
            .expect(1)
            .mount(&server)
            .await;
        let _ = executor.execute(
            "attachments.download",
            json!({"id":"other","destination":"link"}),
        );
        assert_eq!(std::fs::read(target).unwrap(), b"unchanged");
    }

    #[test]
    fn rejects_insecure_hosts_and_invalid_paths() {
        for host in [
            "http://example.com/api/v4",
            "http://localhost/api/v4",
            "https://example.com/other",
        ] {
            assert!(
                HttpExecutor::new(
                    url::Url::parse(host).unwrap(),
                    Secret::new("token".into()),
                    Tier::Admin
                )
                .is_err()
            );
        }
        assert!(
            build_request(
                &url::Url::parse("https://www.wrike.com/api/v4").unwrap(),
                &Secret::new("token".into()),
                Tier::Admin,
                "tasks.get",
                &json!({"id":".."})
            )
            .is_err()
        );
    }
}

#[cfg(test)]
#[path = "executor_redaction_tests.rs"]
mod redaction_tests;
