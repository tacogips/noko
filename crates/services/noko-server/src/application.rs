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
    GraphqlError, GraphqlSchema, Scope, registry::RegistryPrincipal, routine::RoutinePrincipal,
};
use serde_json::{Value, json};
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

struct GraphqlPrincipal {
    principal: AuthenticatedPrincipal,
    authenticated: bool,
    machine_authenticated: bool,
    plugin: noko_graphql::plugin::PluginPrincipal,
}

impl GraphqlPrincipal {
    fn authenticated(principal: AuthenticatedPrincipal, machine_authenticated: bool) -> Self {
        Self {
            principal,
            authenticated: true,
            machine_authenticated,
            plugin: noko_graphql::plugin::PluginPrincipal::Host,
        }
    }
}

/// Result of checking a token against the plugin invocation source.
pub enum PluginAuthentication {
    Unrecognized,
    Rejected,
    /// Legacy proof-less result. This never grants access to a scoped operation.
    Active,
    Verified(PluginPrincipal),
}

/// Authentication sources supplied by the host; no implicit authentication is performed.
#[async_trait]
pub trait PrincipalSources: Send + Sync + 'static {
    async fn plugin_token(&self, bearer: &str) -> PluginAuthentication;
    async fn client_token(&self, bearer: &str) -> Option<AuthenticatedPrincipal>;
    async fn browser_session(&self, headers: &HeaderMap) -> Option<AuthenticatedPrincipal>;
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
        let alias = self.localhost_alias.as_ref().filter(|(authority, _)| {
            parts
                .headers
                .get(header::HOST)
                .and_then(|value| value.to_str().ok())
                == Some(authority.as_str())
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
                self.authenticate(&admitted, &parts.headers, authenticated),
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
                .is_some_and(|principal| principal.authenticated);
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
        authenticated: &mut bool,
    ) -> Result<GraphqlPrincipal, Rejection> {
        let unauthorized = || Rejection::new(StatusCode::UNAUTHORIZED, "invalid_api_key");
        if let Some(token) = admitted.bearer {
            match self.principals.plugin_token(token).await {
                PluginAuthentication::Verified(principal) => {
                    *authenticated = true;
                    return Ok(GraphqlPrincipal {
                        principal: AuthenticatedPrincipal {
                            id: "plugin".to_owned(),
                            scope: Scope::Admin,
                            authoring: false,
                        },
                        authenticated: true,
                        machine_authenticated: false,
                        plugin: noko_graphql::plugin::PluginPrincipal::Invocation(
                            principal.invocation(),
                        ),
                    });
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
                .map(|principal| GraphqlPrincipal::authenticated(principal, true))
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
                .map(|principal| GraphqlPrincipal::authenticated(principal, false))
                .ok_or_else(unauthorized);
        }
        if headers.contains_key(header::COOKIE) {
            return Err(unauthorized());
        }
        self.admission
            .anonymous_scope
            .map(|scope| GraphqlPrincipal {
                principal: AuthenticatedPrincipal {
                    id: "anonymous".to_owned(),
                    scope,
                    authoring: false,
                },
                authenticated: false,
                machine_authenticated: false,
                plugin: noko_graphql::plugin::PluginPrincipal::Host,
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
            .execute_authenticated(
                payload.len(),
                request,
                principal.principal.scope,
                RegistryPrincipal {
                    id: principal.principal.id,
                    locally_trusted: false,
                    authoring: principal.principal.authoring,
                },
                principal.plugin,
                RoutinePrincipal {
                    scope: principal.principal.scope,
                    machine: false,
                    authenticated: principal.machine_authenticated,
                },
                principal.authenticated,
            )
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

fn json_response(status: StatusCode, value: Value, route: Option<Route>) -> Response {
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
