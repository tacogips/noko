//! Composable read-only service status route.
use crate::{AdditionalRequest, AdditionalRoutes, Route, console::ConsoleHost};
use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use http::{HeaderValue, StatusCode, header};
use noko_graphql::console::ConsoleProvider;
use std::sync::Arc;

pub struct OverviewRoutes {
    source: OverviewSource,
    successor: Option<Arc<dyn AdditionalRoutes>>,
    slots: Arc<tokio::sync::Semaphore>,
}
enum OverviewSource {
    Console(ConsoleHost),
    Counts(Arc<dyn Fn() -> Result<(usize, usize), ()> + Send + Sync>),
}
impl OverviewRoutes {
    #[must_use]
    pub fn new(host: ConsoleHost, successor: Option<Arc<dyn AdditionalRoutes>>) -> Self {
        Self {
            source: OverviewSource::Console(host),
            successor,
            slots: Arc::new(tokio::sync::Semaphore::new(4)),
        }
    }

    /// Read live instance and active-instance counts from a host-owned source.
    #[must_use]
    pub fn with_counts(
        counts: Arc<dyn Fn() -> Result<(usize, usize), ()> + Send + Sync>,
        successor: Option<Arc<dyn AdditionalRoutes>>,
    ) -> Self {
        Self {
            source: OverviewSource::Counts(counts),
            successor,
            slots: Arc::new(tokio::sync::Semaphore::new(4)),
        }
    }
}
#[async_trait]
impl AdditionalRoutes for OverviewRoutes {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response> {
        if request.admission.route != Route::Overview {
            return match &self.successor {
                Some(next) => next.handle(request).await,
                None => None,
            };
        }
        let counts = match &self.source {
            OverviewSource::Console(host) => host.instances().await.map(|snapshot| {
                (
                    snapshot.items.len(),
                    snapshot.items.iter().filter(|item| item.active).count(),
                )
            }),
            OverviewSource::Counts(source) => {
                let source = source.clone();
                match self.slots.clone().try_acquire_owned() {
                    Ok(permit) => tokio::task::spawn_blocking(move || {
                        let _permit = permit;
                        source()
                    })
                    .await
                    .unwrap_or(Err(())),
                    Err(_) => Err(()),
                }
            }
        };
        let (status, mut body) = match counts {
            Ok((instances, active)) => (
                StatusCode::OK,
                serde_json::json!({"serviceName":"noko", "instances": instances, "activeInstances": active}),
            ),
            Err(()) => (
                StatusCode::SERVICE_UNAVAILABLE,
                serde_json::json!({"serviceName":"noko", "error":"unavailable"}),
            ),
        };
        body.sort_all_objects();
        let mut response = Response::new(Body::from(body.to_string()));
        *response.status_mut() = status;
        response.headers_mut().insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
        response
            .headers_mut()
            .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
        Some(response)
    }
}
