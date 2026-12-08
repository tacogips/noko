//! The caller identity of one GraphQL request.
//!
//! Host authority and plugin grants are disjoint types: a plugin invocation has
//! no [`Scope`], so no host-scope check can ever be satisfied by a plugin token.

use noko_plugin::auth::AuthenticatedPluginInvocation;

use crate::{Scope, registry::RegistryPrincipal};

/// An operator, client, browser session or anonymous caller admitted by host policy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostPrincipal {
    /// The host scope granted to this caller.
    pub scope: Scope,
    /// Identity and local grants used by host domain providers.
    pub registry: RegistryPrincipal,
    /// Whether the transport verified a credential or session.
    pub authenticated: bool,
    /// Whether a machine client credential was verified, as required by the
    /// restricted routine surface.
    pub client_credential: bool,
}

/// The authenticated caller supplied by the transport.
#[derive(Debug, Clone)]
pub enum GraphqlPrincipal {
    /// Authority derived from host scopes.
    Host(HostPrincipal),
    /// A plugin invocation, authorized exclusively by its own live grants.
    Plugin(AuthenticatedPluginInvocation),
}

impl GraphqlPrincipal {
    /// Whether the transport verified a credential or session for this caller.
    #[must_use]
    pub fn is_authenticated(&self) -> bool {
        match self {
            Self::Host(host) => host.authenticated,
            Self::Plugin(_) => true,
        }
    }
}
