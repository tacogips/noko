//! Root admission, host authentication and bounded request dispatch.

use std::{net::SocketAddr, sync::Arc};

use async_graphql::{Request as GraphqlRequest, async_trait::async_trait};
use axum::{
    Extension, Router,
    body::Body,
    extract::{Request, State},
    response::Response,
};
use bytes::{Bytes, BytesMut};
use http::{HeaderMap, HeaderValue, StatusCode, header};
use http_body_util::BodyExt;
use noko_graphql::{
    GraphqlError, GraphqlPrincipal, GraphqlSchema, HostPrincipal, Scope,
    registry::RegistryPrincipal,
};
use serde_json::{Value, json};
use subtle::ConstantTimeEq;
use tokio::time::{Instant, timeout_at};
use tokio_util::sync::CancellationToken;

use crate::{
    AdmittedRequest, GateConfig, Rejection, Route, SERVER_ID_HEADER, ServerIdentity, admit,
    classify, decode_path, json_type,
    plugin_ingress::{
        PluginDispatchRequest, PluginPrincipal, PluginRoutes, dispatch_plugin_request,
        is_plugin_api, is_plugin_owner_operation,
    },
    security_headers,
};

/// Host-configured Web admission and the optional authority for uncredentialed native requests.
pub struct ServerAdmission {
    pub authority: String,
    pub origin: String,
    pub csrf_token: Vec<u8>,
    pub anonymous_scope: Option<Scope>,
}

/// An authenticated browser or client. Transport never grants local bundle authority.
pub struct AuthenticatedPrincipal {
    pub id: String,
    pub scope: Scope,
    pub authoring: bool,
}

/// Host authority for GraphQL. Plugin invocations never pass through here.
fn host_principal(
    principal: AuthenticatedPrincipal,
    authenticated: bool,
    client_credential: bool,
) -> GraphqlPrincipal {
    GraphqlPrincipal::Host(HostPrincipal {
        scope: principal.scope,
        registry: RegistryPrincipal {
            id: principal.id,
            locally_trusted: false,
            authoring: principal.authoring,
        },
        authenticated,
        client_credential,
    })
}

/// Result of checking a token against the plugin invocation source.
pub enum PluginAuthentication {
    Unrecognized,
    Rejected,
    /// Legacy proof-less result. This never grants access to a scoped operation.
    Active,
    Verified(PluginPrincipal),
}

/// A credential could not be checked, so it is neither accepted nor refused.
///
/// Variants carry no storage paths, causes or credential material.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum PrincipalSourceError {
    #[error("client credential verification unavailable")]
    ClientCredentials,
    #[error("browser session verification unavailable")]
    BrowserSessions,
}

impl PrincipalSourceError {
    fn rejection(self) -> Rejection {
        let code = match self {
            Self::ClientCredentials => "api_auth_unavailable",
            Self::BrowserSessions => "web_auth_unavailable",
        };
        Rejection::new(StatusCode::SERVICE_UNAVAILABLE, code)
    }
}

/// Authentication sources supplied by the host; no implicit authentication is performed.
///
/// `Ok(None)` means the credential is invalid. An error means it could not be checked.
#[async_trait]
pub trait PrincipalSources: Send + Sync + 'static {
    async fn plugin_token(&self, bearer: &str) -> PluginAuthentication;
    async fn client_token(
        &self,
        bearer: &str,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError>;
    async fn browser_session(
        &self,
        headers: &HeaderMap,
    ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError>;
}

/// Bounded requests handed to an explicitly mounted domain handler.
pub struct AdditionalRequest<'a> {
    pub admission: AdmittedRequest<'a>,
    pub headers: &'a HeaderMap,
    pub body: Bytes,
    pub peer: SocketAddr,
    pub cancelled: CancellationToken,
}

/// Host-provided auth, passkey, overview and static handlers.
///
/// Implementations enforce their route-specific authentication and data-access rules.
#[async_trait]
pub trait AdditionalRoutes: Send + Sync + 'static {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response>;
}

/// Host-supplied console bootstrap metadata.
#[derive(Clone, Debug, Default)]
pub struct BootstrapSource {
    pub profile: String,
    pub capabilities: Vec<String>,
    pub configured_port: Option<u16>,
    pub revision: u64,
}

/// Injected services and host policy for the HTTP listener.
pub struct HttpApplication {
    admission: ServerAdmission,
    graphql: Arc<GraphqlSchema>,
    principals: Arc<dyn PrincipalSources>,
    additional: Option<Arc<dyn AdditionalRoutes>>,
    plugin_routes: Option<Arc<dyn PluginRoutes>>,
    identity: ServerIdentity,
    bootstrap: BootstrapSource,
    localhost_alias: Option<(String, String)>,
    loopback_alias: Option<(String, String)>,
    probe_token: Option<zeroize::Zeroizing<String>>,
    plugin_only: bool,
}

impl HttpApplication {
    pub fn new(
        admission: ServerAdmission,
        graphql: Arc<GraphqlSchema>,
        principals: Arc<dyn PrincipalSources>,
        identity: ServerIdentity,
    ) -> Self {
        Self {
            admission,
            graphql,
            principals,
            additional: None,
            plugin_routes: None,
            identity,
            bootstrap: BootstrapSource::default(),
            localhost_alias: None,
            loopback_alias: None,
            probe_token: None,
            plugin_only: false,
        }
    }

    /// Supply profile, capability and configuration state for the bootstrap response.
    #[must_use]
    pub fn with_bootstrap_source(mut self, source: BootstrapSource) -> Self {
        self.bootstrap = source;
        self
    }

    /// Restrict this transport to authenticated plugin invocation operations.
    #[must_use]
    pub fn plugin_only(mut self) -> Self {
        self.plugin_only = true;
        self
    }

    /// Allow the localhost DNS origin on a loopback listener, for WebAuthn.
    /// The host must only call this for a listener bound to loopback.
    #[must_use]
    pub fn with_localhost_alias(mut self, port: u16) -> Self {
        self.localhost_alias = Some((
            format!("localhost:{port}"),
            format!("http://localhost:{port}"),
        ));
        self
    }

    /// Admit a loopback authority only for loopback TCP peers.
    #[must_use]
    pub fn with_loopback_alias(mut self, authority: String, origin: String) -> Self {
        self.loopback_alias = Some((authority, origin));
        self
    }

    /// Install an ephemeral, read-only loopback probe credential.
    #[must_use]
    pub fn with_loopback_probe_token(mut self, token: zeroize::Zeroizing<String>) -> Self {
        self.probe_token = Some(token);
        self
    }

    #[must_use]
    pub fn with_additional_routes(mut self, handlers: Arc<dyn AdditionalRoutes>) -> Self {
        self.additional = Some(handlers);
        self
    }

    /// Mount trusted scoped handlers under the documented plugin API namespace.
    #[must_use]
    pub fn with_plugin_routes(mut self, routes: Arc<dyn PluginRoutes>) -> Self {
        self.plugin_routes = Some(routes);
        self
    }

    pub(super) fn router(self: Arc<Self>) -> Router {
        Router::new().fallback(dispatch).with_state(self)
    }
}

#[derive(Clone)]
pub(super) struct Connection {
    pub peer: SocketAddr,
    pub bound_port: Option<u16>,
    pub deadline: Instant,
    pub cancelled: CancellationToken,
}

async fn dispatch(
    State(application): State<Arc<HttpApplication>>,
    Extension(connection): Extension<Connection>,
    request: Request,
) -> Response {
    let stopped = connection.cancelled.clone();
    let mut authenticated = false;
    let response = tokio::select! {
        biased;
        () = stopped.cancelled() => None,
        response = application.dispatch(connection, request, &mut authenticated) => Some(response),
    };
    response.unwrap_or_else(|| {
        reject_with_identity(
            StatusCode::SERVICE_UNAVAILABLE,
            "Server stopping",
            authenticated.then_some(Route::Graphql),
            authenticated.then_some(&application.identity),
        )
    })
}

impl HttpApplication {
    async fn dispatch(
        &self,
        connection: Connection,
        request: Request,
        authenticated: &mut bool,
    ) -> Response {
        let (parts, body) = request.into_parts();
        let announced = parts
            .headers
            .get(header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.parse::<u64>().ok())
            .map(|value| usize::try_from(value).unwrap_or(usize::MAX))
            .unwrap_or(0);
        let loopback = is_loopback_tcp(connection.peer, connection.bound_port);
        let host = parts
            .headers
            .get(header::HOST)
            .and_then(|value| value.to_str().ok());
        let alias = self
            .loopback_alias
            .as_ref()
            .filter(|(authority, _)| loopback && host == Some(authority.as_str()))
            .or_else(|| {
                self.localhost_alias
                    .as_ref()
                    .filter(|(authority, _)| host == Some(authority.as_str()))
            });
        let gate = GateConfig {
            authority: alias.map_or(&self.admission.authority, |(authority, _)| authority),
            origin: alias.map_or(&self.admission.origin, |(_, origin)| origin),
            csrf_token: &self.admission.csrf_token,
        };
        let admitted = match admit(
            &gate,
            &parts.method,
            parts.uri.path(),
            &parts.headers,
            announced,
        ) {
            Ok(admitted) => admitted,
            Err(error) => {
                let route = decode_path(parts.uri.path())
                    .ok()
                    .and_then(|path| classify(&(&parts.method).into(), &path).ok());
                return rejection(error, route);
            }
        };
        let route = admitted.route;
        if self.plugin_only && route != Route::Graphql && !is_plugin_api(&admitted.components) {
            return reject(StatusCode::NOT_FOUND, "not_found", Some(route));
        }
        if route == Route::Graphql
            && !json_type(
                parts
                    .headers
                    .get(header::CONTENT_TYPE)
                    .and_then(|value| value.to_str().ok()),
            )
        {
            return reject(
                StatusCode::UNSUPPORTED_MEDIA_TYPE,
                "json_content_type_required",
                Some(route),
            );
        }
        let principal = if route == Route::Graphql {
            match timeout_at(
                connection.deadline,
                self.authenticate(&admitted, &parts.headers, loopback, authenticated),
            )
            .await
            {
                Ok(Ok(principal)) => Some(principal),
                Ok(Err(error)) => {
                    return reject_with_identity(
                        error.status,
                        error.code,
                        Some(route),
                        authenticated.then_some(&self.identity),
                    );
                }
                Err(_) => return reject(StatusCode::REQUEST_TIMEOUT, "read_timeout", Some(route)),
            }
        } else {
            None
        };
        let plugin = if route == Route::Graphql {
            None
        } else {
            match timeout_at(
                connection.deadline,
                self.authenticate_plugin_route(&admitted, authenticated),
            )
            .await
            {
                Ok(Ok(plugin)) => plugin,
                Ok(Err(error)) => {
                    return reject_with_identity(
                        error.status,
                        error.code,
                        Some(route),
                        authenticated.then_some(&self.identity),
                    );
                }
                Err(_) => return reject(StatusCode::REQUEST_TIMEOUT, "read_timeout", Some(route)),
            }
        };
        *authenticated = *authenticated
            || plugin.is_some()
            || principal
                .as_ref()
                .is_some_and(GraphqlPrincipal::is_authenticated);
        let identity = authenticated.then_some(&self.identity);
        let payload =
            match timeout_at(connection.deadline, bounded_body(body, admitted.body_limit)).await {
                Ok(Ok(payload)) => payload,
                Ok(Err(error)) => {
                    return reject_with_identity(error.status, error.code, Some(route), identity);
                }
                Err(_) => {
                    return reject_with_identity(
                        StatusCode::REQUEST_TIMEOUT,
                        "read_timeout",
                        Some(route),
                        identity,
                    );
                }
            };
        if let Some(plugin) = plugin {
            let response = dispatch_plugin_request(
                plugin,
                self.plugin_routes.as_deref(),
                PluginDispatchRequest {
                    method: &admitted.method,
                    components: &admitted.components,
                    body: payload,
                    cancelled: connection.cancelled,
                },
            )
            .await;
            return match response {
                Ok(response) => {
                    let mut response = harden(response, Some(route));
                    response
                        .headers_mut()
                        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
                    response
                }
                Err(error) => {
                    if error.status == StatusCode::UNAUTHORIZED {
                        *authenticated = false;
                    }
                    reject_with_identity(
                        error.status,
                        error.code,
                        Some(route),
                        authenticated.then_some(&self.identity),
                    )
                }
            };
        }
        if route == Route::Api
            && admitted.method == crate::RequestMethod::Get
            && admitted.components == ["api", "v1", "bootstrap"]
        {
            let Ok(token) = std::str::from_utf8(&self.admission.csrf_token) else {
                return reject(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "bootstrap_unavailable",
                    Some(route),
                );
            };
            let bound_port = connection.bound_port;
            let configured_port = self.bootstrap.configured_port.or(bound_port);
            let mut response = json_response(
                StatusCode::OK,
                json!({
                    "apiVersion": "v1", "hostKind": "server", "csrfToken": token,
                    "profile": self.bootstrap.profile, "capabilities": self.bootstrap.capabilities,
                    "revision": self.bootstrap.revision,
                    "server": {
                        "revision": self.bootstrap.revision, "isEnabled": true,
                        "configuredPort": configured_port, "boundPort": bound_port,
                        "restartRequired": configured_port != bound_port, "state": "running"
                    }
                }),
                Some(route),
            );
            response
                .headers_mut()
                .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
            return response;
        }
        match route {
            Route::Health => {
                json_response(StatusCode::OK, json!({"serviceName":"noko"}), Some(route))
            }
            Route::Graphql => {
                let Some(principal) = principal else {
                    return reject(StatusCode::UNAUTHORIZED, "invalid_api_key", Some(route));
                };
                self.graphql(principal, &payload, identity).await
            }
            _ => {
                let response = match &self.additional {
                    Some(handlers) => {
                        handlers
                            .handle(AdditionalRequest {
                                admission: admitted,
                                headers: &parts.headers,
                                body: payload,
                                peer: connection.peer,
                                cancelled: connection.cancelled,
                            })
                            .await
                    }
                    None => None,
                };
                match response {
                    Some(response) => harden(response, Some(route)),
                    None if matches!(route, Route::Api | Route::Auth) => json_response(
                        StatusCode::NOT_FOUND,
                        json!({"error":{"code":"not_found","message":"Unknown API route"},"revision":2}),
                        Some(route),
                    ),
                    None => reject(StatusCode::NOT_FOUND, "not_found", Some(route)),
                }
            }
        }
    }

    async fn authenticate(
        &self,
        admitted: &AdmittedRequest<'_>,
        headers: &HeaderMap,
        loopback: bool,
        authenticated: &mut bool,
    ) -> Result<GraphqlPrincipal, Rejection> {
        let unauthorized = || Rejection::new(StatusCode::UNAUTHORIZED, "invalid_api_key");
        if let Some(token) = admitted.bearer {
            if probe_token_matches(self.probe_token.as_deref(), token, loopback) {
                *authenticated = true;
                return Ok(host_principal(
                    AuthenticatedPrincipal {
                        id: "local-probe".to_owned(),
                        scope: Scope::Read,
                        authoring: false,
                    },
                    true,
                    true,
                ));
            }
            match self.principals.plugin_token(token).await {
                PluginAuthentication::Verified(principal) => {
                    *authenticated = true;
                    return Ok(GraphqlPrincipal::Plugin(principal.invocation()));
                }
                PluginAuthentication::Active => {
                    *authenticated = true;
                    // All currently mounted GraphQL domains are owner registry operations.
                    return Err(Rejection::new(StatusCode::FORBIDDEN, "scope_insufficient"));
                }
                PluginAuthentication::Rejected => return Err(unauthorized()),
                PluginAuthentication::Unrecognized
                    if token.starts_with(crate::PLUGIN_TOKEN_PREFIX) =>
                {
                    return Err(unauthorized());
                }
                PluginAuthentication::Unrecognized => {}
            }
            if self.plugin_only {
                return Err(unauthorized());
            }
            return self
                .principals
                .client_token(token)
                .await
                .map_err(PrincipalSourceError::rejection)?
                .map(|principal| host_principal(principal, true, true))
                .ok_or_else(unauthorized);
        }
        if self.plugin_only {
            return Err(unauthorized());
        }
        if admitted.browser {
            return self
                .principals
                .browser_session(headers)
                .await
                .map_err(PrincipalSourceError::rejection)?
                .map(|principal| host_principal(principal, true, false))
                .ok_or_else(unauthorized);
        }
        if headers.contains_key(header::COOKIE) {
            return Err(unauthorized());
        }
        self.admission
            .anonymous_scope
            .map(|scope| {
                let anonymous = AuthenticatedPrincipal {
                    id: "anonymous".to_owned(),
                    scope,
                    authoring: false,
                };
                host_principal(anonymous, false, false)
            })
            .ok_or_else(unauthorized)
    }

    async fn authenticate_plugin_route(
        &self,
        admitted: &AdmittedRequest<'_>,
        authenticated: &mut bool,
    ) -> Result<Option<PluginPrincipal>, Rejection> {
        let plugin_api = is_plugin_api(&admitted.components);
        let plugin_prefix = admitted
            .bearer
            .is_some_and(|token| token.starts_with(crate::PLUGIN_TOKEN_PREFIX));
        if !plugin_api && !plugin_prefix {
            return Ok(None);
        }
        let unauthorized = || Rejection::new(StatusCode::UNAUTHORIZED, "authentication_required");
        let forbidden = || Rejection::new(StatusCode::FORBIDDEN, "scope_insufficient");
        let token = admitted.bearer.ok_or_else(unauthorized)?;
        let owner = is_plugin_owner_operation(&admitted.components);
        match self.principals.plugin_token(token).await {
            PluginAuthentication::Verified(principal) if plugin_api && !owner => {
                Ok(Some(principal))
            }
            PluginAuthentication::Verified(principal) => {
                let rejection = principal.reject_owner();
                *authenticated = rejection.status != StatusCode::UNAUTHORIZED;
                Err(rejection)
            }
            PluginAuthentication::Active => {
                *authenticated = true;
                Err(forbidden())
            }
            PluginAuthentication::Rejected => Err(unauthorized()),
            PluginAuthentication::Unrecognized if plugin_prefix => Err(unauthorized()),
            PluginAuthentication::Unrecognized => {
                let _client = self
                    .principals
                    .client_token(token)
                    .await
                    .map_err(PrincipalSourceError::rejection)?
                    .ok_or_else(unauthorized)?;
                *authenticated = true;
                if owner {
                    // Ordinary owner routes retain their existing route-specific checks.
                    Ok(None)
                } else {
                    // This ingress never promotes an ordinary client into plugin authority.
                    Err(forbidden())
                }
            }
        }
    }

    async fn graphql(
        &self,
        principal: GraphqlPrincipal,
        payload: &[u8],
        identity: Option<&ServerIdentity>,
    ) -> Response {
        let route = Some(Route::Graphql);
        let Ok(request) = serde_json::from_slice::<GraphqlRequest>(payload) else {
            return reject_with_identity(
                StatusCode::BAD_REQUEST,
                "invalid_graphql_request",
                route,
                identity,
            );
        };
        match self
            .graphql
            .execute_as(payload.len(), request, principal)
            .await
        {
            Ok(response) => match serde_json::to_value(response) {
                Ok(response) => json_with_identity(StatusCode::OK, response, route, identity),
                Err(_) => reject_with_identity(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "response_encoding_failed",
                    route,
                    identity,
                ),
            },
            Err(GraphqlError::PayloadTooLarge) => reject_with_identity(
                StatusCode::PAYLOAD_TOO_LARGE,
                "PAYLOAD_TOO_LARGE",
                route,
                identity,
            ),
            Err(GraphqlError::ScopeInsufficient) => {
                reject_with_identity(StatusCode::FORBIDDEN, "scope_insufficient", route, identity)
            }
            Err(GraphqlError::AuthenticationRequired) => reject_with_identity(
                StatusCode::UNAUTHORIZED,
                "authentication_required",
                route,
                None,
            ),
            Err(_) => reject_with_identity(
                StatusCode::BAD_REQUEST,
                "invalid_graphql_document",
                route,
                identity,
            ),
        }
    }
}

fn is_loopback_tcp(peer: SocketAddr, bound_port: Option<u16>) -> bool {
    bound_port.is_some() && peer.ip().is_loopback()
}

fn probe_token_matches(expected: Option<&String>, supplied: &str, loopback: bool) -> bool {
    loopback
        && expected
            .is_some_and(|expected| bool::from(supplied.as_bytes().ct_eq(expected.as_bytes())))
}

async fn bounded_body(mut body: Body, limit: usize) -> Result<Bytes, Rejection> {
    let mut payload = BytesMut::new();
    while let Some(frame) = body.frame().await {
        let frame =
            frame.map_err(|_| Rejection::new(StatusCode::BAD_REQUEST, "invalid_request_body"))?;
        if let Ok(bytes) = frame.into_data() {
            if bytes.len() > limit - payload.len() {
                return Err(Rejection::new(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "body_too_large",
                ));
            }
            payload.extend_from_slice(&bytes);
        }
    }
    Ok(payload.freeze())
}

fn rejection(error: Rejection, route: Option<Route>) -> Response {
    reject(error.status, error.code, route)
}

pub(super) fn reject(status: StatusCode, code: &'static str, route: Option<Route>) -> Response {
    reject_with_identity(status, code, route, None)
}

fn reject_with_identity(
    status: StatusCode,
    code: &'static str,
    route: Option<Route>,
    identity: Option<&ServerIdentity>,
) -> Response {
    let body = if route == Some(Route::Graphql) && status == StatusCode::PAYLOAD_TOO_LARGE {
        json!({"errors":[{"message":"PAYLOAD_TOO_LARGE","extensions":{"code":"PAYLOAD_TOO_LARGE"}}]})
    } else {
        json!({"error":code})
    };
    json_with_identity(status, body, route, identity)
}

fn json_with_identity(
    status: StatusCode,
    mut value: Value,
    route: Option<Route>,
    identity: Option<&ServerIdentity>,
) -> Response {
    if let Some(identity) = identity {
        identity.add_origin(&mut value);
        let mut response = json_response(status, value, route);
        response
            .headers_mut()
            .insert(SERVER_ID_HEADER, identity.id_header());
        return response;
    }
    json_response(status, value, route)
}

fn json_response(status: StatusCode, mut value: Value, route: Option<Route>) -> Response {
    value.sort_all_objects();
    let mut response = Response::new(Body::from(value.to_string()));
    *response.status_mut() = status;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    harden(response, route)
}

fn harden(mut response: Response, route: Option<Route>) -> Response {
    let rejection = response.status().is_client_error() || response.status().is_server_error();
    response
        .headers_mut()
        .extend(security_headers(route, rejection));
    response
}

#[cfg(test)]
mod probe_tests {
    use super::*;
    use noko_graphql::plugin::{
        Plugin, PluginActionResult, PluginError, PluginPrincipal, PluginProvider,
    };

    struct Sources;
    #[async_trait]
    impl PrincipalSources for Sources {
        async fn plugin_token(&self, _: &str) -> PluginAuthentication {
            PluginAuthentication::Unrecognized
        }
        async fn client_token(
            &self,
            _: &str,
        ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
            Ok(None)
        }
        async fn browser_session(
            &self,
            _: &HeaderMap,
        ) -> Result<Option<AuthenticatedPrincipal>, PrincipalSourceError> {
            Ok(None)
        }
    }

    struct Plugins;
    #[async_trait]
    impl PluginProvider for Plugins {
        async fn list(&self, _: &PluginPrincipal) -> Result<Vec<Plugin>, PluginError> {
            Ok(vec![])
        }
        async fn get(&self, _: &PluginPrincipal, _: &str) -> Result<Plugin, PluginError> {
            Err(PluginError)
        }
        async fn set_enabled(
            &self,
            _: &PluginPrincipal,
            _: &str,
            _: bool,
        ) -> Result<Plugin, PluginError> {
            Err(PluginError)
        }
        async fn run(
            &self,
            _: &PluginPrincipal,
            _: &str,
            _: &str,
            _: &str,
            _: &[String],
        ) -> Result<PluginActionResult, PluginError> {
            Err(PluginError)
        }
    }

    #[tokio::test]
    async fn dispatch_rejects_remote_probe_and_loopback_alias() {
        let app = HttpApplication::new(
            ServerAdmission {
                authority: "0.0.0.0:1234".into(),
                origin: "http://0.0.0.0:1234".into(),
                csrf_token: vec![],
                anonymous_scope: None,
            },
            Arc::new(GraphqlSchema::plugin_only(Arc::new(Plugins))),
            Arc::new(Sources),
            ServerIdentity::new(uuid::Uuid::new_v4(), "fixture").unwrap(),
        )
        .with_loopback_alias("127.0.0.1:1234".into(), "http://127.0.0.1:1234".into())
        .with_loopback_probe_token(zeroize::Zeroizing::new("fixture-probe".into()));
        for (peer, host, bearer, expected, expected_auth) in [
            (
                "192.0.2.1:4567",
                "0.0.0.0:1234",
                true,
                StatusCode::UNAUTHORIZED,
                false,
            ),
            (
                "192.0.2.1:4567",
                "127.0.0.1:1234",
                true,
                StatusCode::FORBIDDEN,
                false,
            ),
            (
                "127.0.0.1:4567",
                "127.0.0.1:1234",
                false,
                StatusCode::UNAUTHORIZED,
                false,
            ),
            // Plugin-only schemas reject host principals after authentication.
            (
                "127.0.0.1:4567",
                "127.0.0.1:1234",
                true,
                StatusCode::UNAUTHORIZED,
                true,
            ),
        ] {
            let body = r#"{"query":"{ __typename }"}"#;
            let mut builder = Request::builder()
                .method("POST")
                .uri("/graphql")
                .header(header::HOST, host)
                .header(header::CONTENT_TYPE, "application/json")
                .header(header::CONTENT_LENGTH, body.len());
            if bearer {
                builder = builder.header(header::AUTHORIZATION, "Bearer fixture-probe");
            }
            let request = builder.body(Body::from(body)).unwrap();
            let connection = Connection {
                peer: peer.parse().unwrap(),
                bound_port: Some(1234),
                deadline: Instant::now() + std::time::Duration::from_secs(5),
                cancelled: CancellationToken::new(),
            };
            let mut authenticated = false;
            let response = app.dispatch(connection, request, &mut authenticated).await;
            assert_eq!(response.status(), expected, "peer={peer} host={host}");
            assert_eq!(authenticated, expected_auth);
        }
    }

    #[test]
    fn probe_credential_requires_loopback_and_exact_token() {
        let secret = "fixture-probe".to_owned();
        assert!(probe_token_matches(Some(&secret), "fixture-probe", true));
        assert!(!probe_token_matches(Some(&secret), "fixture-probe", false));
        assert!(!probe_token_matches(Some(&secret), "different", true));
        assert!(!probe_token_matches(None, "fixture-probe", true));
        let local = "127.0.0.1:1234".parse().unwrap();
        let remote = "192.0.2.1:1234".parse().unwrap();
        assert!(probe_token_matches(
            Some(&secret),
            "fixture-probe",
            is_loopback_tcp(local, Some(80))
        ));
        assert!(!probe_token_matches(
            Some(&secret),
            "fixture-probe",
            is_loopback_tcp(remote, Some(80))
        ));
        assert!(!probe_token_matches(
            Some(&secret),
            "fixture-probe",
            is_loopback_tcp(local, None)
        ));
    }
}
