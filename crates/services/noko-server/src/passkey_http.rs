//! Composable HTTP transport for passkey and device authorization.

use crate::passkeys::{
    DevicePoll, DiscoverableResult, PasskeyError, PasskeyService, PasskeySession,
    PublicKeyCredential, RegisterPublicKeyCredential,
};
use crate::{
    AdditionalRequest, AdditionalRoutes, BROWSER_SESSION_COOKIE, RequestMethod, Route, json_type,
};
use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use http::{HeaderMap, HeaderValue, StatusCode, header};
use noko_clock::Clock;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;
use tokio::sync::Semaphore;
use tokio_util::task::AbortOnDropHandle;

const BODY_LIMIT: usize = 64 * 1024;

/// An auth handler that can delegate unrelated routes to a successor.
pub struct PasskeyRoutes {
    service: Option<Arc<PasskeyService>>,
    clock: Arc<dyn Clock>,
    successor: Option<Arc<dyn AdditionalRoutes>>,
    slots: Arc<Semaphore>,
}
impl PasskeyRoutes {
    /// Construct the transport using the same trusted service and clock as the host.
    pub fn new(
        service: Arc<PasskeyService>,
        clock: Arc<dyn Clock>,
        successor: Option<Arc<dyn AdditionalRoutes>>,
    ) -> Self {
        Self {
            service: Some(service),
            clock,
            successor,
            slots: Arc::new(Semaphore::new(8)),
        }
    }

    /// Keep auth routes fail-closed when the credential store cannot be opened.
    pub fn unavailable(
        clock: Arc<dyn Clock>,
        successor: Option<Arc<dyn AdditionalRoutes>>,
    ) -> Self {
        Self {
            service: None,
            clock,
            successor,
            slots: Arc::new(Semaphore::new(8)),
        }
    }
}

#[derive(Clone, Copy)]
enum Endpoint {
    Status,
    RegisterOptions,
    RegisterFinish,
    LoginOptions,
    LoginFinish,
    DeviceStart,
    DeviceInfo,
    DevicePoll,
    DeviceCancel,
    Logout,
}
impl Endpoint {
    fn parse(path: &[String]) -> Option<Self> {
        let p: Vec<&str> = path.iter().map(String::as_str).collect();
        match p.as_slice() {
            ["api", "v1", "auth", "status"] => Some(Self::Status),
            ["api", "v1", "auth", "register", "options"] => Some(Self::RegisterOptions),
            ["api", "v1", "auth", "register", "finish"] => Some(Self::RegisterFinish),
            ["api", "v1", "auth", "login", "options"] => Some(Self::LoginOptions),
            ["api", "v1", "auth", "login", "finish"] => Some(Self::LoginFinish),
            ["api", "v1", "auth", "device", "start"] => Some(Self::DeviceStart),
            ["api", "v1", "auth", "device", "info"] => Some(Self::DeviceInfo),
            ["api", "v1", "auth", "device", "poll"] => Some(Self::DevicePoll),
            ["api", "v1", "auth", "device", "cancel"] => Some(Self::DeviceCancel),
            ["api", "v1", "auth", "logout"] => Some(Self::Logout),
            _ => None,
        }
    }
    fn native(self) -> bool {
        matches!(
            self,
            Self::DeviceStart | Self::DevicePoll | Self::DeviceCancel
        )
    }
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Invitation {
    invitation: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Login {
    #[serde(rename = "deviceID")]
    device_id: Option<String>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Finish<T> {
    #[serde(rename = "ceremonyID")]
    ceremony_id: String,
    credential: T,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DeviceId {
    #[serde(rename = "deviceID")]
    device_id: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DeviceSecret {
    #[serde(rename = "deviceID")]
    device_id: String,
    #[serde(rename = "deviceSecret")]
    device_secret: String,
}

#[async_trait]
impl AdditionalRoutes for PasskeyRoutes {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response> {
        if request.admission.route != Route::Auth {
            return match &self.successor {
                Some(next) => next.handle(request).await,
                None => None,
            };
        }
        let Some(endpoint) = Endpoint::parse(&request.admission.components) else {
            return Some(failure(StatusCode::NOT_FOUND, "not_found"));
        };
        let Some(service) = self.service.as_ref() else {
            return Some(failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "service_unavailable",
            ));
        };
        let valid_method = if matches!(endpoint, Endpoint::Status) {
            matches!(request.admission.method, RequestMethod::Get)
        } else {
            matches!(request.admission.method, RequestMethod::Post)
        };
        if !valid_method {
            return Some(failure(
                StatusCode::METHOD_NOT_ALLOWED,
                "method_not_allowed",
            ));
        }
        if request.body.len() > BODY_LIMIT {
            return Some(failure(StatusCode::PAYLOAD_TOO_LARGE, "body_too_large"));
        }
        let origin = request
            .headers
            .get(header::ORIGIN)
            .and_then(|v| v.to_str().ok());
        if endpoint.native() && request.headers.contains_key(header::ORIGIN)
            || !endpoint.native()
                && !matches!(endpoint, Endpoint::Status)
                && origin != Some(service.origin())
        {
            return Some(failure(StatusCode::FORBIDDEN, "invalid_origin"));
        }
        if !matches!(endpoint, Endpoint::Status)
            && !json_type(
                request
                    .headers
                    .get(header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok()),
            )
        {
            return Some(failure(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                "json_content_type_required",
            ));
        }
        let Ok(permit) = Arc::clone(&self.slots).try_acquire_owned() else {
            return Some(failure(
                StatusCode::SERVICE_UNAVAILABLE,
                "service_unavailable",
            ));
        };
        let service = Arc::clone(service);
        let now = self.clock.now();
        let body = request.body;
        let headers = request.headers.clone();
        let task = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            dispatch(&service, endpoint, &body, &headers, now)
        });
        Some(
            AbortOnDropHandle::new(task).await.unwrap_or_else(|_| {
                failure(StatusCode::SERVICE_UNAVAILABLE, "service_unavailable")
            }),
        )
    }
}
fn parse<T: for<'a> Deserialize<'a>>(bytes: &[u8]) -> Result<T, PasskeyError> {
    serde_json::from_slice(bytes).map_err(|_| PasskeyError::InvalidRequest)
}
fn dispatch(
    service: &PasskeyService,
    endpoint: Endpoint,
    body: &[u8],
    headers: &HeaderMap,
    now: chrono::DateTime<chrono::Utc>,
) -> Response {
    match execute(service, endpoint, body, headers, now) {
        Ok(response) => response,
        Err(error) => error_response(error),
    }
}
fn execute(
    service: &PasskeyService,
    endpoint: Endpoint,
    body: &[u8],
    headers: &HeaderMap,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<Response, PasskeyError> {
    match endpoint {
        Endpoint::Status => {
            let user = match cookie(headers) {
                Some(token) => service.is_authenticated(token, now)?,
                None => None,
            };
            Ok(reply(
                json!({"method":"passkey", "origin":service.origin(), "status": if user.is_some() { "signed-in" } else { "signed-out" }, "user": user.map(|user| user.name)}),
            ))
        }
        Endpoint::RegisterOptions => {
            let input: Invitation = parse(body)?;
            let challenge = service.begin_invited_registration(&input.invitation, now)?;
            let public = serde_json::to_value(challenge.response.public_key)
                .map_err(|_| PasskeyError::StoreUnavailable)?;
            let excluded = public
                .get("excludeCredentials")
                .and_then(Value::as_array)
                .map(|v| {
                    v.iter()
                        .filter_map(|v| v.get("id").and_then(Value::as_str))
                        .collect::<Vec<_>>()
                })
                .unwrap_or_default();
            Ok(reply(
                json!({"ceremonyID":challenge.ceremony_id, "publicKey":public, "excludeCredentials":excluded}),
            ))
        }
        Endpoint::RegisterFinish => {
            let input: Finish<RegisterPublicKeyCredential> = parse(body)?;
            browser_session(
                service,
                service.finish_registration(&input.ceremony_id, &input.credential, now)?,
                now,
            )
        }
        Endpoint::LoginOptions => {
            let input: Login = parse(body)?;
            let challenge =
                service.begin_discoverable_authentication(input.device_id.as_deref(), now)?;
            Ok(reply(
                json!({"ceremonyID":challenge.ceremony_id, "publicKey":challenge.response.public_key}),
            ))
        }
        Endpoint::LoginFinish => {
            let input: Finish<PublicKeyCredential> = parse(body)?;
            match service.finish_discoverable_authentication(
                &input.ceremony_id,
                &input.credential,
                now,
            )? {
                DiscoverableResult::Browser(session) => browser_session(service, session, now),
                DiscoverableResult::DeviceAuthorized => Ok(reply(json!({"status":"authorized"}))),
            }
        }
        Endpoint::DeviceStart => {
            let _: Empty = parse(body)?;
            let device = service.start_device(now)?;
            Ok(reply(
                json!({"deviceID":device.id,"deviceSecret":device.secret.as_str(),"code":device.code,"verificationURL":device.verification_url}),
            ))
        }
        Endpoint::DeviceInfo => {
            let input: DeviceId = parse(body)?;
            let info = service.device_info(&input.device_id, now)?;
            Ok(reply(json!({"code":info.code,"origin":info.origin})))
        }
        Endpoint::DevicePoll => {
            let input: DeviceSecret = parse(body)?;
            match service.poll_device(&input.device_id, &input.device_secret, now)? {
                DevicePoll::Pending => Ok(reply(json!({"status":"pending"}))),
                DevicePoll::Authorized(session) => {
                    let user = service
                        .is_authenticated(&session.token, now)?
                        .ok_or(PasskeyError::Unauthorized)?;
                    Ok(reply(
                        json!({"status":"authorized", "token":session.token.as_str(), "user":user.name}),
                    ))
                }
            }
        }
        Endpoint::DeviceCancel => {
            let input: DeviceSecret = parse(body)?;
            service.cancel_device(&input.device_id, &input.device_secret, now)?;
            Ok(reply(json!({"status":"cancelled"})))
        }
        Endpoint::Logout => {
            let _: Empty = parse(body)?;
            if let Some(token) = cookie(headers) {
                service.logout(token)?;
            }
            let mut response = reply(json!({"status":"signed-out"}));
            set_cookie(&mut response, "", service.origin(), true)?;
            Ok(response)
        }
    }
}
fn browser_session(
    service: &PasskeyService,
    session: PasskeySession,
    now: chrono::DateTime<chrono::Utc>,
) -> Result<Response, PasskeyError> {
    let user = service
        .is_authenticated(&session.token, now)?
        .ok_or(PasskeyError::Unauthorized)?;
    let mut response = reply(json!({"user":user.name}));
    set_cookie(&mut response, &session.token, service.origin(), false)?;
    Ok(response)
}
fn set_cookie(
    response: &mut Response,
    token: &str,
    origin: &str,
    clear: bool,
) -> Result<(), PasskeyError> {
    let secure = if origin.starts_with("https://") {
        "; Secure"
    } else {
        ""
    };
    let age = if clear { 0 } else { 28800 };
    let value = format!(
        "{BROWSER_SESSION_COOKIE}={token}; Path=/; HttpOnly; SameSite=Strict; Max-Age={age}{secure}"
    );
    response.headers_mut().insert(
        header::SET_COOKIE,
        HeaderValue::from_str(&value).map_err(|_| PasskeyError::StoreUnavailable)?,
    );
    Ok(())
}
fn cookie(headers: &HeaderMap) -> Option<&str> {
    let mut selected = None;
    for value in headers.get_all(header::COOKIE) {
        for pair in value.to_str().ok()?.split(';') {
            let pair = pair.trim();
            let (name, token) = match pair.split_once('=') {
                Some((name, token)) => (name.trim(), token),
                None if pair == BROWSER_SESSION_COOKIE => return None,
                None => continue,
            };
            if name == BROWSER_SESSION_COOKIE
                && (token.len() != 43
                    || !token
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
                    || selected.replace(token).is_some())
            {
                return None;
            }
        }
    }
    selected
}
fn reply(value: Value) -> Response {
    response(StatusCode::OK, value)
}
fn failure(status: StatusCode, code: &str) -> Response {
    response(status, json!({"error":{"code":code,"message":code}}))
}
fn response(status: StatusCode, value: Value) -> Response {
    let mut response = Response::new(Body::from(value.to_string()));
    *response.status_mut() = status;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}
fn error_response(error: PasskeyError) -> Response {
    let (status, code) = match error {
        PasskeyError::Capacity => (StatusCode::TOO_MANY_REQUESTS, "capacity"),
        PasskeyError::Expired => (StatusCode::GONE, "expired"),
        PasskeyError::Unauthorized | PasskeyError::NotFound => {
            (StatusCode::UNAUTHORIZED, "unauthorized")
        }
        PasskeyError::StoreUnavailable
        | PasskeyError::OriginMismatch
        | PasskeyError::MigrationRequired
        | PasskeyError::MigrationUnsupported
        | PasskeyError::MigrationConflict
        | PasskeyError::InvalidOrigin => (StatusCode::SERVICE_UNAVAILABLE, "service_unavailable"),
        _ => (StatusCode::BAD_REQUEST, "invalid_request"),
    };
    failure(status, code)
}

#[cfg(test)]
mod tests {
    use super::{reply, set_cookie};
    use http::header;
    use serde_json::json;

    #[test]
    fn https_session_and_clearing_cookies_are_secure_and_http_only() {
        for (clear, expected_age) in [(false, "Max-Age=28800"), (true, "Max-Age=0")] {
            let mut response = reply(json!({}));
            set_cookie(&mut response, "fixture", "https://noko.fixture.test", clear).unwrap();
            let cookie = response.headers()[header::SET_COOKIE].to_str().unwrap();
            assert!(cookie.contains("; Secure"));
            assert!(cookie.contains("; HttpOnly"));
            assert!(cookie.contains(expected_age));
        }
    }
}
