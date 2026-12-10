//! Listener and Work ingress lifecycle for catalog-backed applications.

use super::{CatalogServerPorts, invalid};
use noko_graphql::execution::ExecutionRejection;
use noko_publicweb::browser::{BrowserBridge, GuardedFetch};
use std::sync::Arc;

/// Failure to compose or serve a catalog-backed application.
#[derive(Debug, thiserror::Error)]
pub enum CatalogServeError {
    #[error("trusted execution configuration rejected")]
    Configuration(ExecutionRejection),
    #[error("server listener failed: {0}")]
    Listener(#[from] std::io::Error),
}

/// Compose the production catalog host and serve an already-bound listener.
pub async fn serve_catalog<F, B>(
    listener: tokio::net::TcpListener,
    ports: CatalogServerPorts<F, B>,
    limits: crate::ConnectionLimits,
    shutdown: tokio_util::sync::CancellationToken,
) -> Result<(), CatalogServeError>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    let application = crate::HttpApplication::with_catalog_execution(ports)
        .map_err(CatalogServeError::Configuration)?;
    crate::serve(listener, Arc::new(application), limits, shutdown).await?;
    Ok(())
}

/// Serve a catalog listener and own its trusted admitted Work queue until drained.
/// The host retains the handover host for recovery when a publisher cannot settle.
pub async fn serve_catalog_with_work<F, B>(
    listener: tokio::net::TcpListener,
    ports: CatalogServerPorts<F, B>,
    limits: crate::ConnectionLimits,
    shutdown: tokio_util::sync::CancellationToken,
    ingress: crate::work_execution::WorkIngress,
    host: Arc<noko_graphql::handover::RuntimeHandoverHost>,
) -> Result<(), CatalogServeError>
where
    F: GuardedFetch + Clone + Send + Sync + 'static,
    B: BrowserBridge + Clone + Send + Sync + 'static,
{
    let store = ports.builtins.store.clone();
    let clock = ports.builtins.clock.clone();
    if !ingress.uses_store(&store) {
        return Err(CatalogServeError::Configuration(invalid()));
    }
    let catalog = ports.factory.clone();
    let (application, _, factory) = crate::HttpApplication::catalog_execution_parts(ports)
        .map_err(CatalogServeError::Configuration)?;
    let factory = crate::work_execution::with_catalog_callees(factory, &catalog);
    // Bound before the listener runs, so admission preflights with this catalog.
    ingress.bind_callee_preflight(factory.clone());
    let executor = crate::work_execution::ClaimedWorkExecutor {
        factory,
        host,
        store,
        clock,
    };
    let listener_shutdown = shutdown.clone();
    let listener = async {
        let result = crate::serve(
            listener,
            Arc::new(application),
            limits,
            listener_shutdown.clone(),
        )
        .await;
        listener_shutdown.cancel();
        result
    };
    let (result, ()) = tokio::join!(listener, ingress.drive(executor, shutdown));
    result?;
    Ok(())
}
