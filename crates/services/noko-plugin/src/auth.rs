//! Shared plugin-bearer dispatch and active authorization policy.

use std::{fmt, time::Instant};

use thiserror::Error;

use crate::{
    invocation::{
        InvocationId, PLUGIN_BEARER_PREFIX, PluginInvocationContext, PluginInvocationRegistry,
    },
    manifest::PluginId,
};

/// Result of handling the plugin-bearer prefix before ordinary API key authentication.
#[derive(Debug)]
#[must_use]
pub enum HttpBearerDispatch {
    /// The bearer is absent or has a different prefix.
    ContinueOrdinary,
    /// A claimed plugin bearer is unknown, malformed, expired, or revoked. Return HTTP 401.
    Unauthorized,
    /// One verified invocation. This handle rechecks liveness on each operation.
    Plugin(AuthenticatedPluginInvocation),
}

/// Host operation after classification by the trusted transport's routing policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginHostOperation<'a> {
    /// Owner-management operations are always forbidden for plugin credentials.
    OwnerControl,
    /// A plugin-authorized operation with an exact scope and optional plugin target.
    Scoped {
        required_scope: &'a str,
        target_plugin: Option<&'a PluginId>,
    },
}

/// Shared failure semantics for HTTP and the dedicated plugin socket.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum PluginAuthorizationError {
    #[error("plugin authentication required")]
    Unauthorized,
    #[error("plugin operation forbidden")]
    Forbidden,
}

impl PluginAuthorizationError {
    /// Status for transports that use HTTP semantics.
    pub fn status_code(self) -> u16 {
        match self {
            Self::Unauthorized => 401,
            Self::Forbidden => 403,
        }
    }
}

/// Authenticated plugin principal. Keeping the principal does not keep its lease active.
#[derive(Clone)]
pub struct AuthenticatedPluginInvocation {
    registry: PluginInvocationRegistry,
    invocation_id: InvocationId,
}

impl AuthenticatedPluginInvocation {
    /// Check the bound invocation is still active and return its current authorization metadata.
    pub fn context(
        &self,
        now: Instant,
    ) -> Result<PluginInvocationContext, PluginAuthorizationError> {
        self.registry
            .with_active(self.invocation_id, now, Clone::clone)
            .ok_or(PluginAuthorizationError::Unauthorized)
    }

    /// Authorize one classified operation against the live registry.
    pub fn authorize(
        &self,
        operation: PluginHostOperation<'_>,
        now: Instant,
    ) -> Result<PluginInvocationContext, PluginAuthorizationError> {
        self.registry
            .with_active(self.invocation_id, now, |context| match operation {
                PluginHostOperation::Scoped {
                    required_scope,
                    target_plugin,
                } if context.effective_scopes().contains(required_scope)
                    && target_plugin.is_none_or(|id| id == context.plugin_id()) =>
                {
                    Ok(context.clone())
                }
                _ => Err(PluginAuthorizationError::Forbidden),
            })
            .ok_or(PluginAuthorizationError::Unauthorized)?
    }
}

impl fmt::Debug for AuthenticatedPluginInvocation {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("AuthenticatedPluginInvocation")
            .field("invocation_id", &self.invocation_id)
            .finish_non_exhaustive()
    }
}

impl PluginInvocationRegistry {
    /// Stage 1 HTTP authentication of an already parsed raw bearer.
    pub fn dispatch_http_bearer(&self, bearer: Option<&str>, now: Instant) -> HttpBearerDispatch {
        let Some(bearer) = bearer.filter(|token| token.starts_with(PLUGIN_BEARER_PREFIX)) else {
            return HttpBearerDispatch::ContinueOrdinary;
        };
        match self.authenticate_principal(bearer, now) {
            Ok(principal) => HttpBearerDispatch::Plugin(principal),
            Err(_) => HttpBearerDispatch::Unauthorized,
        }
    }

    /// Authenticate the dedicated plugin socket, which has no ordinary auth path.
    pub fn authenticate_plugin_socket(
        &self,
        bearer: Option<&str>,
        now: Instant,
    ) -> Result<AuthenticatedPluginInvocation, PluginAuthorizationError> {
        self.authenticate_principal(bearer.ok_or(PluginAuthorizationError::Unauthorized)?, now)
    }

    fn authenticate_principal(
        &self,
        bearer: &str,
        now: Instant,
    ) -> Result<AuthenticatedPluginInvocation, PluginAuthorizationError> {
        let invocation_id = self
            .authenticate(bearer, now)
            .ok_or(PluginAuthorizationError::Unauthorized)?;
        Ok(AuthenticatedPluginInvocation {
            registry: self.clone(),
            invocation_id,
        })
    }
}
