//! Principal-specific request admission and execution.
//!
//! Host and plugin requests take separate paths. A plugin request is never
//! evaluated against a host scope, and no host principal is attached to it.

use std::time::Instant;

use async_graphql::{Request, Response};
use noko_plugin::{
    auth::{AuthenticatedPluginInvocation, PluginAuthorizationError, PluginHostOperation},
    manifest::PluginId,
};

use super::{GraphqlSchema, MountedPolicy, MountedSchema};
use crate::{
    Domain, GraphqlError, GraphqlPreflight, GraphqlPrincipal, HostPrincipal, RootKind, Scope,
    authorize_roots,
    configuration::ConfigurationPrincipal,
    console::ConsolePrincipal,
    definition::DefinitionPrincipal,
    execution::ExecutionPrincipal,
    plugin::{InvocationDispatchExpired, PluginPrincipal},
    preflight::{
        admit_document_with_authorization, authorize_plugin_document, authorize_routine_document,
    },
    providers::BotPrincipal,
    registry::RegistryPrincipal,
    routine::RoutinePrincipal,
};

impl GraphqlSchema {
    /// Execute a registry-only schema for a host caller that supplied no
    /// transport authentication.
    ///
    /// Caller scope and registry identity come from the host.
    pub async fn execute(
        &self,
        raw_body_bytes: usize,
        request: Request,
        scope: Scope,
        principal: RegistryPrincipal,
    ) -> Result<Response, GraphqlError> {
        if !matches!(self.schema, MountedSchema::Registry(_)) {
            return Err(GraphqlError::ScopeInsufficient);
        }
        self.execute_host(
            raw_body_bytes,
            request,
            HostPrincipal {
                scope,
                registry: principal,
                authenticated: false,
                client_credential: false,
            },
        )
        .await
    }

    /// Execute only after admitting the exact request and all its operation
    /// roots for the transport-authenticated principal.
    pub async fn execute_as(
        &self,
        raw_body_bytes: usize,
        request: Request,
        principal: GraphqlPrincipal,
    ) -> Result<Response, GraphqlError> {
        match principal {
            GraphqlPrincipal::Host(host) => self.execute_host(raw_body_bytes, request, host).await,
            GraphqlPrincipal::Plugin(invocation) => {
                self.execute_plugin(raw_body_bytes, request, invocation)
                    .await
            }
        }
    }

    /// Host-only adapter taking split registry and routine principals, with no
    /// transport authentication.
    ///
    /// Plugins must use [`Self::execute_as`] with [`GraphqlPrincipal::Plugin`].
    ///
    /// # Errors
    ///
    /// Returns [`GraphqlError::ScopeInsufficient`] if `plugin_principal` is not
    /// [`PluginPrincipal::Host`] or the routine scope differs from `scope`, and
    /// otherwise any host admission error.
    pub async fn execute_as_routine(
        &self,
        raw_body_bytes: usize,
        request: Request,
        scope: Scope,
        principal: RegistryPrincipal,
        plugin_principal: PluginPrincipal,
        routine_principal: RoutinePrincipal,
    ) -> Result<Response, GraphqlError> {
        self.execute_authenticated(
            raw_body_bytes,
            request,
            scope,
            principal,
            plugin_principal,
            routine_principal,
            false,
        )
        .await
    }

    /// Host-only adapter taking split registry and routine principals, with
    /// authentication supplied by the transport.
    ///
    /// `routine_principal.authenticated` states whether a machine client
    /// credential was verified. `routine_principal.machine` is ignored because
    /// the schema decides whether the restricted machine surface applies.
    ///
    /// Plugins must use [`Self::execute_as`] with [`GraphqlPrincipal::Plugin`].
    ///
    /// # Errors
    ///
    /// Returns [`GraphqlError::ScopeInsufficient`] if `plugin_principal` is not
    /// [`PluginPrincipal::Host`] or the routine scope differs from `scope`, and
    /// otherwise any host admission error.
    #[allow(clippy::too_many_arguments)]
    pub async fn execute_authenticated(
        &self,
        raw_body_bytes: usize,
        request: Request,
        scope: Scope,
        principal: RegistryPrincipal,
        plugin_principal: PluginPrincipal,
        routine_principal: RoutinePrincipal,
        authenticated: bool,
    ) -> Result<Response, GraphqlError> {
        if !matches!(plugin_principal, PluginPrincipal::Host) || routine_principal.scope != scope {
            return Err(GraphqlError::ScopeInsufficient);
        }
        self.execute_host(
            raw_body_bytes,
            request,
            HostPrincipal {
                scope,
                registry: principal,
                authenticated,
                client_credential: routine_principal.authenticated,
            },
        )
        .await
    }

    async fn execute_host(
        &self,
        raw_body_bytes: usize,
        mut request: Request,
        host: HostPrincipal,
    ) -> Result<Response, GraphqlError> {
        let HostPrincipal {
            scope,
            registry,
            authenticated,
            client_credential,
        } = host;
        // A plugin-only mount serves authenticated plugin invocations alone.
        if matches!(self.schema, MountedSchema::PluginOnly(_)) {
            return Err(GraphqlError::AuthenticationRequired);
        }
        let full = matches!(&self.schema, MountedSchema::Profiled(schema) if schema.full);
        let new_domain_identity =
            full && (authenticated || registry.locally_trusted) && !registry.id.trim().is_empty();
        let policy = MountedPolicy {
            profile: self.profile,
            plugins: !matches!(self.schema, MountedSchema::Registry(_)),
            routines: matches!(
                self.schema,
                MountedSchema::Routines(_) | MountedSchema::Profiled(_)
            ),
            profile_domains: matches!(self.schema, MountedSchema::Profiled(_)),
            new_domain_identity,
        };
        let (admitted, authorized) = admit_document_with_authorization(
            &preflight(raw_body_bytes, &request),
            &request.query,
            |kind, field| authorize_roots([(kind, field)], scope, &policy).is_ok(),
        )?;
        let routine_principal = RoutinePrincipal {
            scope,
            machine: self.restricted_machine,
            authenticated: client_credential,
        };
        if self.restricted_machine
            && let Err(error) =
                authorize_routine_document(&admitted, &request.variables, &routine_principal)
        {
            return Ok(Response::from_errors(vec![error]));
        }
        if !authorized {
            return Err(GraphqlError::ScopeInsufficient);
        }
        request.set_parsed_query(admitted);
        if new_domain_identity {
            request = request.data(BotPrincipal {
                id: registry.id.clone(),
                scope,
                locally_trusted: registry.locally_trusted,
            });
        }
        if let Some(host) = &self.operator_host {
            request = request.data(std::sync::Arc::clone(host));
        }
        if let Some(sources) = &self.view_sources {
            request = request
                .data(crate::loop_views::LoopViewProvider(std::sync::Arc::clone(
                    &sources.loop_views,
                )))
                .data(crate::session_views::SessionListProvider(
                    std::sync::Arc::clone(&sources.session_list),
                ))
                .data(crate::session_views::SessionViewProvider(
                    std::sync::Arc::clone(&sources.session_views),
                ))
                .data(crate::instance_views::InstanceViewProvider(
                    std::sync::Arc::clone(&sources.instance_views),
                ));
        }
        let request = request
            .data(crate::operator::OperatorAuthentication(authenticated))
            .data(DefinitionPrincipal {
                id: registry.id.clone(),
                scope,
            })
            .data(ExecutionPrincipal::from_registry(&registry, scope))
            .data(ConsolePrincipal {
                authenticated,
                scope,
            })
            .data(ConfigurationPrincipal {
                authenticated,
                scope,
            })
            .data(registry)
            .data(PluginPrincipal::Host)
            .data(routine_principal);
        Ok(self.dispatch(request).await)
    }

    async fn execute_plugin(
        &self,
        raw_body_bytes: usize,
        mut request: Request,
        invocation: AuthenticatedPluginInvocation,
    ) -> Result<Response, GraphqlError> {
        invocation
            .context(Instant::now())
            .map_err(|_| GraphqlError::AuthenticationRequired)?;
        let (admitted, mounted) = admit_document_with_authorization(
            &preflight(raw_body_bytes, &request),
            &request.query,
            |kind, field| self.mounts_plugin_root(kind, field),
        )?;
        // The invocation's own grants decide authority for every root.
        authorize_plugin_document(&admitted, &request.variables, |required_scope, id| {
            authorize_grant(&invocation, required_scope, id)
        })?;
        if !mounted {
            return Err(GraphqlError::ScopeInsufficient);
        }
        request.set_parsed_query(admitted);
        // Host principals are deliberately absent, so a host resolver reached
        // by mistake fails closed.
        let response = self
            .dispatch(request.data(PluginPrincipal::Invocation(invocation)))
            .await;
        if response.errors.iter().any(|error| {
            error
                .source
                .as_ref()
                .is_some_and(|source| source.is::<InvocationDispatchExpired>())
        }) {
            return Err(GraphqlError::AuthenticationRequired);
        }
        Ok(response)
    }

    /// Whether this schema mounts a plugin-domain root. This grants no authority.
    fn mounts_plugin_root(&self, kind: RootKind, field: &str) -> bool {
        !matches!(self.schema, MountedSchema::Registry(_))
            && self
                .profile
                .root(kind, field)
                .is_some_and(|root| root.domain == Domain::Plugins)
    }

    async fn dispatch(&self, request: Request) -> Response {
        match &self.schema {
            MountedSchema::PluginOnly(schema) => schema.execute(request).await,
            MountedSchema::Registry(schema) => schema.execute(request).await,
            MountedSchema::Plugins(schema) => schema.execute(request).await,
            MountedSchema::Routines(schema) => schema.execute(request).await,
            MountedSchema::Profiled(schema) => schema.execute(request).await,
        }
    }
}

fn preflight(raw_body_bytes: usize, request: &Request) -> GraphqlPreflight {
    GraphqlPreflight {
        raw_body_bytes,
        operation_name: request.operation_name.clone(),
    }
}

fn authorize_grant(
    invocation: &AuthenticatedPluginInvocation,
    required_scope: &str,
    id: &str,
) -> Result<(), GraphqlError> {
    let id = PluginId::parse(id).map_err(|_| GraphqlError::ScopeInsufficient)?;
    invocation
        .authorize(
            PluginHostOperation::Scoped {
                required_scope,
                target_plugin: Some(&id),
            },
            Instant::now(),
        )
        .map(|_| ())
        .map_err(|error| match error {
            PluginAuthorizationError::Unauthorized => GraphqlError::AuthenticationRequired,
            PluginAuthorizationError::Forbidden => GraphqlError::ScopeInsufficient,
        })
}
