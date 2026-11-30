//! Shared active plugin authorization for HTTP and host-mounted plugin ingress.

use std::{fmt, sync::Arc, time::Instant};

use async_graphql::async_trait::async_trait;
use axum::response::Response;
use bytes::Bytes;
use http::StatusCode;
use noko_plugin::{
    auth::{
        AuthenticatedPluginInvocation, HttpBearerDispatch, PluginAuthorizationError,
        PluginHostOperation,
    },
    invocation::{PluginInvocationContext, PluginInvocationRegistry},
    manifest::PluginId,
};
use tokio_util::sync::CancellationToken;

use crate::{PluginAuthentication, Rejection, RequestMethod};

type MonotonicTime = Arc<dyn Fn() -> Instant + Send + Sync>;

/// The shared credential authority for native HTTP and the dedicated plugin transport.
#[derive(Clone)]
pub struct PluginIngress {
    registry: PluginInvocationRegistry,
    now: MonotonicTime,
}

impl PluginIngress {
    pub fn new(
        registry: PluginInvocationRegistry,
        monotonic_now: impl Fn() -> Instant + Send + Sync + 'static,
    ) -> Self {
        Self {
            registry,
            now: Arc::new(monotonic_now),
        }
    }

    /// Check the plugin prefix before ordinary HTTP authorization.
    pub fn dispatch_http(&self, bearer: &str) -> PluginAuthentication {
        match self
            .registry
            .dispatch_http_bearer(Some(bearer), (self.now)())
        {
            HttpBearerDispatch::ContinueOrdinary => PluginAuthentication::Unrecognized,
            HttpBearerDispatch::Unauthorized => PluginAuthentication::Rejected,
            HttpBearerDispatch::Plugin(active) => {
                PluginAuthentication::Verified(self.principal(active))
            }
        }
    }

    /// Authenticate only a plugin bearer for a dedicated host-owned transport.
    pub fn authenticate_socket(
        &self,
        bearer: Option<&str>,
    ) -> Result<PluginPrincipal, PluginAuthorizationError> {
        self.registry
            .authenticate_plugin_socket(bearer, (self.now)())
            .map(|active| self.principal(active))
    }

    fn principal(&self, active: AuthenticatedPluginInvocation) -> PluginPrincipal {
        PluginPrincipal {
            active,
            now: Arc::clone(&self.now),
        }
    }
}

/// An authenticated plugin handle that rechecks its active invocation on every use.
#[derive(Clone)]
pub struct PluginPrincipal {
    active: AuthenticatedPluginInvocation,
    now: MonotonicTime,
}

impl PluginPrincipal {
    pub(super) fn invocation(&self) -> AuthenticatedPluginInvocation {
        self.active.clone()
    }

    /// Reauthorize against the live registry at the host operation boundary.
    pub fn authorize(
        &self,
        operation: PluginHostOperation<'_>,
    ) -> Result<PluginInvocationContext, PluginAuthorizationError> {
        self.active.authorize(operation, (self.now)())
    }

    pub(super) fn reject_owner(&self) -> Rejection {
        match self.authorize(PluginHostOperation::OwnerControl) {
            Err(error) => authorization_rejection(error),
            Ok(_) => Rejection::new(StatusCode::FORBIDDEN, "scope_insufficient"),
        }
    }
}

impl fmt::Debug for PluginPrincipal {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("PluginPrincipal")
            .field("active", &self.active)
            .finish_non_exhaustive()
    }
}

/// A scoped operation selected by trusted host routing policy.
pub struct ScopedPluginOperation {
    pub required_scope: String,
    pub target: Option<PluginId>,
}

/// Classification supplied by the host API adapter.
pub enum PluginRouteOperation {
    Scoped(ScopedPluginOperation),
    OwnerControl,
}

/// A bounded, normalized request from an admitted plugin transport.
pub struct PluginDispatchRequest<'a> {
    pub method: &'a RequestMethod,
    pub components: &'a [String],
    pub body: Bytes,
    pub cancelled: CancellationToken,
}

/// A dispatch to an explicitly mounted scoped operation, with no bearer or raw headers.
pub struct AuthorizedPluginRequest<'a> {
    pub request: PluginDispatchRequest<'a>,
    pub operation: ScopedPluginOperation,
    pub context: PluginInvocationContext,
    pub principal: PluginPrincipal,
}

/// Host-mounted plugin API operations. Classification must derive the exact scope
/// and target from trusted routing policy, never a caller-supplied scope.
#[async_trait]
pub trait PluginRoutes: Send + Sync + 'static {
    fn classify(
        &self,
        method: &RequestMethod,
        components: &[String],
    ) -> Option<PluginRouteOperation>;
    async fn handle(&self, request: AuthorizedPluginRequest<'_>) -> Response;
}

/// Dispatch a bounded request over the existing plugin API namespace.
///
/// The future dedicated socket can share this policy after normalizing its request.
pub async fn dispatch_plugin_request(
    principal: PluginPrincipal,
    routes: Option<&dyn PluginRoutes>,
    request: PluginDispatchRequest<'_>,
) -> Result<Response, Rejection> {
    if request.cancelled.is_cancelled() {
        return Err(Rejection::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "server_stopping",
        ));
    }
    if !is_plugin_api(request.components) || is_plugin_owner_operation(request.components) {
        return Err(principal.reject_owner());
    }
    // Invalidated credentials take precedence over missing or unknown mounts.
    principal
        .active
        .context((principal.now)())
        .map_err(authorization_rejection)?;
    let routes = routes.ok_or_else(|| Rejection::new(StatusCode::NOT_FOUND, "not_found"))?;
    let operation = match routes.classify(request.method, request.components) {
        Some(PluginRouteOperation::Scoped(operation)) => operation,
        Some(PluginRouteOperation::OwnerControl) => return Err(principal.reject_owner()),
        None => return Err(Rejection::new(StatusCode::NOT_FOUND, "not_found")),
    };
    let context = principal
        .authorize(PluginHostOperation::Scoped {
            required_scope: &operation.required_scope,
            target_plugin: operation.target.as_ref(),
        })
        .map_err(authorization_rejection)?;
    Ok(routes
        .handle(AuthorizedPluginRequest {
            request,
            operation,
            context,
            principal,
        })
        .await)
}

pub(super) fn is_plugin_api(components: &[String]) -> bool {
    matches!(components, [api, version, plugin, ..] if api == "api" && version == "v1" && plugin == "plugin")
}

pub(super) fn is_plugin_owner_operation(components: &[String]) -> bool {
    is_plugin_api(components)
        && components.get(3).is_some_and(|name| {
            matches!(
                name.as_str(),
                "install"
                    | "update"
                    | "uninstall"
                    | "link"
                    | "unlink"
                    | "enable"
                    | "disable"
                    | "purge-state"
                    | "config-dir"
                    | "list"
                    | "log"
                    | "action"
                    | "owner"
            )
        })
}

fn authorization_rejection(error: PluginAuthorizationError) -> Rejection {
    match error {
        PluginAuthorizationError::Unauthorized => {
            Rejection::new(StatusCode::UNAUTHORIZED, "authentication_required")
        }
        PluginAuthorizationError::Forbidden => {
            Rejection::new(StatusCode::FORBIDDEN, "scope_insufficient")
        }
    }
}
